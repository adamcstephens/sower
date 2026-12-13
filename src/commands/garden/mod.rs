//! `sower garden` — drive the garden admin socket from the CLI.
//!
//! Mirrors the activator handler/protocol style but inverted: the garden BEAM
//! binds the socket and this command is the client. It connects over a
//! `UnixStream`, sends one `{v, id, kind, payload}` request envelope, streams
//! the reply frames, and exits with the terminal `complete` frame's exit code.

use anyhow::Result;
use clap::{Args, Subcommand};
use std::path::PathBuf;

use crate::commands::seed::SeedType;

mod client;
mod config;
mod protocol;

#[derive(Debug, Args)]
pub struct GardenArgs {
    /// Path to the garden admin socket. Overrides the config file and default.
    #[arg(long, env = "SOWER_ADMIN_SOCKET", global = true)]
    socket: Option<PathBuf>,

    /// JSON config file (repeatable). Defaults: root=/etc/sower/client.json,
    /// non-root=$XDG_CONFIG_HOME/sower/client.json. Honored key: admin_socket.
    /// Later files override earlier ones; --socket overrides all.
    #[arg(
        long = "config-file",
        short = 'c',
        env = "SOWER_CONFIG_FILE",
        global = true
    )]
    config_file: Vec<PathBuf>,

    #[command(subcommand)]
    command: GardenCommand,
}

#[derive(Debug, Subcommand)]
enum GardenCommand {
    /// Trigger pending deployments, or scope deployment by type or subscription.
    /// Wait for all deployments to finish and report their results.
    Trigger(TriggerArgs),
    /// Request a reload (the same path as a SIGHUP).
    Reload,
    /// Report the garden version, running deployments, and pending seeds.
    Status,
    /// Discard this garden's identity and enroll a new one. The recovery path
    /// for a garden the server no longer knows.
    Reregister,
}

#[derive(Debug, Args)]
struct TriggerArgs {
    /// Scope the deployment to a seed type.
    #[arg(long = "type")]
    seed_type: Option<SeedType>,

    /// Scope the deployment to a single subscription sid.
    #[arg(long)]
    sid: Option<String>,

    /// Force deployment even if identical to a previous success.
    #[arg(long)]
    force: bool,

    /// Return once the garden queues the deployments.
    #[arg(long)]
    no_wait: bool,

    /// Include request, deployment and seed IDs.
    #[arg(long)]
    verbose: bool,

    /// Stream live deployment output, labelled by seed.
    #[arg(long, conflicts_with = "no_wait")]
    logs: bool,

    /// Maximum seconds to wait for completion (default: 3600).
    /// Expiry or Ctrl-C stops observation, not deployment.
    #[arg(long, conflicts_with = "no_wait", value_parser = clap::value_parser!(u32).range(1..=86_400))]
    timeout: Option<u32>,
}

impl TriggerArgs {
    fn timeout_seconds(&self) -> u32 {
        if self.no_wait {
            30
        } else {
            self.timeout.unwrap_or(3600)
        }
    }
}

pub fn run(args: GardenArgs) -> Result<()> {
    let GardenArgs {
        socket,
        config_file,
        command,
    } = args;

    let socket = config::resolve_socket(socket, &config_file)?;
    let line = build_request_line(&request_id(), &command)?;

    let trigger = match &command {
        GardenCommand::Trigger(trigger) => Some(trigger),
        _ => None,
    };
    let exit_code = client::run_request(&socket, &line, trigger)?;
    if exit_code != 0 {
        std::process::exit(exit_code);
    }
    Ok(())
}

fn build_request_line(id: &str, command: &GardenCommand) -> Result<String> {
    match command {
        GardenCommand::Trigger(trigger) => protocol::deploy_request(
            id,
            trigger.seed_type.map(SeedType::as_str),
            trigger.sid.as_deref(),
            trigger.force,
            !trigger.no_wait,
            trigger.timeout_seconds(),
            trigger.logs,
        ),
        GardenCommand::Reload => protocol::reload_request(id),
        GardenCommand::Status => protocol::status_request(id),
        GardenCommand::Reregister => protocol::reregister_request(id),
    }
}

fn request_id() -> String {
    std::process::id().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn json(line: &str) -> Value {
        serde_json::from_str(line).unwrap()
    }

    #[test]
    fn reregister_builds_reregister_kind() {
        let v = json(&build_request_line("1", &GardenCommand::Reregister).unwrap());
        assert_eq!(v["kind"], "reregister");
        assert!(v.get("payload").is_none());
    }

    #[test]
    fn trigger_without_type_or_sid_requests_pending_deployments() {
        let cmd = GardenCommand::Trigger(TriggerArgs {
            seed_type: None,
            sid: None,
            force: false,
            no_wait: false,
            verbose: false,
            logs: false,
            timeout: None,
        });
        let v = json(&build_request_line("1", &cmd).unwrap());
        assert_eq!(v["kind"], "deploy");
        assert!(v["payload"].get("seed_type").is_none());
        assert!(v["payload"].get("sid").is_none());
        assert_eq!(v["payload"]["wait"], true);
        assert_eq!(v["payload"]["timeout"], 3600);
    }

    #[test]
    fn trigger_by_type_without_waiting_builds_deploy_kind() {
        let cmd = GardenCommand::Trigger(TriggerArgs {
            seed_type: Some(SeedType::Nixos),
            sid: None,
            force: false,
            no_wait: true,
            verbose: false,
            logs: false,
            timeout: None,
        });
        let v = json(&build_request_line("1", &cmd).unwrap());
        assert_eq!(v["kind"], "deploy");
        assert_eq!(v["payload"]["seed_type"], "nixos");
        assert_eq!(v["payload"]["wait"], false);
        assert_eq!(v["payload"]["timeout"], 30);
    }

    #[test]
    fn trigger_by_sid_without_waiting_builds_deploy_kind() {
        let cmd = GardenCommand::Trigger(TriggerArgs {
            seed_type: None,
            sid: Some("abc".to_string()),
            force: true,
            no_wait: true,
            verbose: false,
            logs: false,
            timeout: None,
        });
        let v = json(&build_request_line("1", &cmd).unwrap());
        assert_eq!(v["kind"], "deploy");
        assert_eq!(v["payload"]["sid"], "abc");
        assert_eq!(v["payload"]["force"], true);
        assert_eq!(v["payload"]["wait"], false);
        assert_eq!(v["payload"]["timeout"], 30);
    }

    #[test]
    fn reload_builds_reload_kind() {
        let v = json(&build_request_line("1", &GardenCommand::Reload).unwrap());
        assert_eq!(v["kind"], "reload");
        assert!(v.get("payload").is_none());
    }

    #[test]
    fn status_builds_status_kind() {
        let v = json(&build_request_line("1", &GardenCommand::Status).unwrap());
        assert_eq!(v["kind"], "status");
        assert!(v.get("payload").is_none());
    }

    #[test]
    fn trigger_waits_with_default_timeout() {
        let cmd = GardenCommand::Trigger(TriggerArgs {
            seed_type: Some(SeedType::Nixos),
            sid: None,
            force: true,
            no_wait: false,
            verbose: false,
            logs: false,
            timeout: None,
        });
        let v = json(&build_request_line("1", &cmd).unwrap());
        assert_eq!(v["kind"], "deploy");
        assert_eq!(v["payload"]["wait"], true);
        assert_eq!(v["payload"]["timeout"], 3600);
        assert_eq!(v["payload"]["force"], true);
    }

    #[test]
    fn trigger_defaults_to_waiting_and_validates_opt_out() {
        use clap::Parser;

        #[derive(Parser)]
        struct Cli {
            #[command(flatten)]
            garden: GardenArgs,
        }

        let cli = Cli::try_parse_from(["garden", "trigger", "--sid", "abc"]).unwrap();
        let v = json(&build_request_line("1", &cli.garden.command).unwrap());
        assert_eq!(v["kind"], "deploy");
        assert_eq!(v["payload"]["wait"], true);
        assert_eq!(v["payload"]["timeout"], 3600);
        assert_eq!(v["payload"]["logs"], false);

        let cli = Cli::try_parse_from(["garden", "trigger", "--logs", "--verbose"]).unwrap();
        let v = json(&build_request_line("1", &cli.garden.command).unwrap());
        assert_eq!(v["payload"]["logs"], true);

        let cli = Cli::try_parse_from(["garden", "trigger", "--sid", "abc", "--no-wait"]).unwrap();
        let v = json(&build_request_line("1", &cli.garden.command).unwrap());
        assert_eq!(v["kind"], "deploy");
        assert_eq!(v["payload"]["wait"], false);
        assert_eq!(v["payload"]["timeout"], 30);

        for args in [
            vec!["garden", "trigger", "--logs", "--no-wait"],
            vec![
                "garden",
                "trigger",
                "--sid",
                "abc",
                "--no-wait",
                "--timeout",
                "10",
            ],
            vec!["garden", "trigger", "--sid", "abc", "--timeout", "0"],
            vec!["garden", "trigger", "--sid", "abc", "--timeout", "86401"],
            vec!["garden", "trigger", "--sid", "abc", "--timeout", "invalid"],
            vec!["garden", "trigger", "--sid", "abc", "--wait"],
        ] {
            assert!(Cli::try_parse_from(args).is_err());
        }
        let cli =
            Cli::try_parse_from(["garden", "trigger", "--sid", "abc", "--timeout", "75"]).unwrap();
        let v = json(&build_request_line("1", &cli.garden.command).unwrap());
        assert_eq!(v["kind"], "deploy");
        assert_eq!(v["payload"]["wait"], true);
        assert_eq!(v["payload"]["timeout"], 75);
    }
}
