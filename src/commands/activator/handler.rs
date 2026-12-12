use anyhow::{Context, Result, anyhow};
use std::io::{BufRead, Write};
use std::sync::{Arc, Mutex};

use super::activate::{self, OutputCallback, REQ_REBOOT, SEED_HOME_MANAGER, SEED_NIXOS};
use super::log_tee::CallbackSlot;
use super::protocol::{Request, Response, ResponseType};

const VALID_MODES: &[&str] = &["switch", "boot", "test", "dry-activate"];

pub type SharedWriter = Arc<Mutex<dyn Write + Send>>;

pub(super) struct NetworkContext<'a> {
    pub policy: &'a std::path::Path,
    pub peer: super::peercred::PeerCredentials,
    pub activation_authorized: bool,
}

pub fn run<R: BufRead>(reader: R, writer: SharedWriter, slot: &CallbackSlot) -> Result<()> {
    handle_request(reader, writer, slot, None, None)
}

pub(super) fn handle_request<R: BufRead>(
    mut reader: R,
    writer: SharedWriter,
    slot: &CallbackSlot,
    network: Option<NetworkContext<'_>>,
    retention_state_homes: Option<&std::path::Path>,
) -> Result<()> {
    let send = |resp: &Response| send_response(&writer, resp);

    let req = match read_request(&mut reader) {
        Ok(req) => req,
        Err(err) => {
            tracing::error!(?err, "Failed to read request");
            send(&Response::error("", err.to_string()));
            return Ok(());
        }
    };

    if req.kind == "network" {
        let result = (|| -> Result<Option<String>> {
            if req.id.is_empty() {
                return Err(anyhow!("missing request ID"));
            }
            let context = network.as_ref().ok_or_else(|| {
                anyhow!("network requests require an authorized socket and network policy")
            })?;
            super::network::request(context.policy, context.peer, &req)
        })();
        let exit_code = match result {
            Ok(output) => {
                if let Some(output) = output {
                    send(&Response::output(&req.id, output));
                }
                0
            }
            Err(error) => {
                send(&Response::error(&req.id, format!("{error:#}")));
                1
            }
        };
        send(&Response::complete(&req.id, exit_code));
        return Ok(());
    }
    if network
        .as_ref()
        .is_some_and(|context| !context.activation_authorized)
    {
        send(&Response::error("", "unauthorized"));
        return Ok(());
    }

    if matches!(req.kind.as_str(), "retain-nixos" | "retain-home-manager") {
        let result = (|| -> Result<()> {
            anyhow::ensure!(!req.id.is_empty(), "missing request ID");
            anyhow::ensure!(
                req.path.is_empty() && req.mode.is_empty() && req.reason.is_empty(),
                "retention does not accept caller-supplied paths or activation options"
            );
            let keep = req.keep.context("missing retention count")?;
            match (req.kind.as_str(), req.username.as_deref()) {
                ("retain-nixos", None) => crate::commands::retention::system(keep),
                ("retain-home-manager", Some(name)) => {
                    let homes = retention_state_homes
                        .context("socket activator has no configured Home Manager state homes")?;
                    crate::commands::retention::home_manager(name, keep, homes)
                }
                _ => Err(anyhow!("invalid retention target")),
            }
        })();
        let code = match result {
            Ok(()) => 0,
            Err(e) => {
                send(&Response::error(&req.id, format!("{e:#}")));
                1
            }
        };
        send(&Response::complete(&req.id, code));
        return Ok(());
    }

    tracing::info!(
        "Received request id={} type={} path={} mode={} reason={}",
        req.id,
        req.kind,
        req.path,
        req.mode,
        req.reason
    );

    if let Err(err) = validate(&req) {
        tracing::warn!(id = %req.id, %err, "Invalid request");
        send(&Response::error(req.id, err.to_string()));
        return Ok(());
    }

    let cb_writer = Arc::clone(&writer);
    let cb_id = req.id.clone();
    let callback: OutputCallback = Arc::new(move |line: &str, is_error: bool| {
        let resp = if is_error {
            Response::error(&cb_id, line)
        } else {
            Response::output(&cb_id, line)
        };
        let mut w = cb_writer.lock().unwrap();
        if serde_json::to_writer(&mut *w, &resp).is_ok() {
            let _ = w.write_all(b"\n");
        }
    });

    slot.set(Arc::clone(&callback));
    let exit_code = match activate::run(&req, callback) {
        Ok(code) => code,
        Err(err) => {
            tracing::error!(id = %req.id, r#type = %req.kind, %err, "Request failed");
            send(&Response {
                id: req.id.clone(),
                kind: ResponseType::Error,
                data: err.to_string(),
                exit_code: None,
            });
            1
        }
    };
    slot.clear();

    send(&Response::complete(req.id, exit_code));
    Ok(())
}

pub fn send_response(writer: &SharedWriter, resp: &Response) {
    let mut w = writer.lock().unwrap();
    if let Err(err) = serde_json::to_writer(&mut *w, resp) {
        tracing::error!(?err, "Failed to send response");
        return;
    }
    if let Err(err) = w.write_all(b"\n") {
        tracing::error!(?err, "Failed to send response");
    }
}

fn read_request<R: BufRead>(reader: &mut R) -> Result<Request> {
    let mut line = String::new();
    let n = reader.read_line(&mut line).context("read request")?;
    if n == 0 {
        return Err(anyhow!("empty request"));
    }
    serde_json::from_str(&line).context("invalid JSON")
}

fn validate(req: &Request) -> Result<()> {
    if req.id.is_empty() {
        return Err(anyhow!("missing request ID"));
    }
    if req.kind == REQ_REBOOT {
        return Ok(());
    }
    if req.kind != SEED_NIXOS && req.kind != SEED_HOME_MANAGER {
        return Err(anyhow!("invalid type: {}", req.kind));
    }
    validate_store_path(&req.path)?;
    if req.kind == SEED_NIXOS && !VALID_MODES.contains(&req.mode.as_str()) {
        return Err(anyhow!("invalid mode: {}", req.mode));
    }
    Ok(())
}

fn validate_store_path(path: &str) -> Result<()> {
    if !path.starts_with("/nix/store/") {
        return Err(anyhow!("path must be in /nix/store"));
    }
    if path.split('/').any(|part| part == "..") {
        return Err(anyhow!("invalid path"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retention_rejects_paths_and_ambiguous_accounts() {
        for json in [
            r#"{"id":"test","type":"retain-nixos","path":"/tmp/other","keep":1}"#,
            r#"{"id":"test","type":"retain-nixos","username":"alice","keep":1}"#,
            r#"{"id":"test","type":"retain-home-manager","path":"/tmp/other","username":"alice","keep":1}"#,
            r#"{"id":"test","type":"retain-home-manager","keep":1}"#,
        ] {
            let writer = Arc::new(Mutex::new(Vec::new()));
            run(json.as_bytes(), writer.clone(), &CallbackSlot::new()).unwrap();
            let out = writer.lock().unwrap();
            let responses = serde_json::Deserializer::from_slice(&out)
                .into_iter::<Response>()
                .collect::<Result<Vec<_>, _>>()
                .unwrap();
            assert!(matches!(responses[0].kind, ResponseType::Error));
            assert_eq!(responses[1].exit_code, Some(1));
        }
    }

    #[test]
    fn home_manager_retention_requires_service_configuration() {
        let input = br#"{"id":"hm","type":"retain-home-manager","username":"alice","keep":1}"#;
        let writer = Arc::new(Mutex::new(Vec::new()));
        run(&input[..], writer.clone(), &CallbackSlot::new()).unwrap();
        let out = writer.lock().unwrap();
        let mut responses = serde_json::Deserializer::from_slice(&out).into_iter::<Response>();
        let error = responses.next().unwrap().unwrap();
        assert!(matches!(error.kind, ResponseType::Error));
        assert!(
            error
                .data
                .contains("no configured Home Manager state homes")
        );
        assert_eq!(responses.next().unwrap().unwrap().exit_code, Some(1));
    }

    #[test]
    fn rejects_legacy_services_request() {
        let input = br#"{"id":"old","type":"services","seeds":[{"name":"foo","path":"/nix/store/aaa-foo"}]}"#;
        let writer = Arc::new(Mutex::new(Vec::new()));
        run(&input[..], writer.clone(), &CallbackSlot::new()).unwrap();

        let response: Response = serde_json::from_slice(&writer.lock().unwrap()).unwrap();
        assert_eq!(response.id, "old");
        assert!(matches!(response.kind, ResponseType::Error));
        assert_eq!(response.data, "invalid type: services");
    }
}
