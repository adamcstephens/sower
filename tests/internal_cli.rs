use std::process::Command;

#[test]
fn retention_is_hidden_from_public_help_and_has_no_top_level_alias() {
    let help = Command::new(env!("CARGO_BIN_EXE_sower"))
        .arg("--help")
        .output()
        .unwrap();
    assert!(help.status.success());
    let help = String::from_utf8(help.stdout).unwrap();
    assert!(!help.contains("internal"));
    assert!(!help.contains("retain-profile"));

    let old_command = Command::new(env!("CARGO_BIN_EXE_sower"))
        .args(["retain-profile", "--help"])
        .output()
        .unwrap();
    assert!(!old_command.status.success());
    assert!(String::from_utf8_lossy(&old_command.stderr).contains("unrecognized subcommand"));
}

#[test]
fn internal_retention_dispatches_with_the_existing_arguments() {
    let missing_profile = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("sower-cli-{}-missing/profile", std::process::id()));
    let output = Command::new(env!("CARGO_BIN_EXE_sower"))
        .args(["internal", "retain-profile"])
        .arg(missing_profile)
        .arg("2")
        .output()
        .unwrap();
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
}
