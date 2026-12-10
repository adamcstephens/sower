use anyhow::{Context, Result, ensure};
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsStr;
use std::fs::{self, File};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;

use super::activate::SEED_NIXOS;
use super::protocol::Request;

const SYSTEM: &str = "/nix/var/nix/profiles/system";

pub(super) fn activation_lock(kind: &str) -> Result<File> {
    let directory = if kind == SEED_NIXOS {
        Path::new(SYSTEM).parent().unwrap().to_owned()
    } else {
        home()?
    };
    if rustix::process::geteuid().is_root() {
        trusted_directory(&directory)?;
    }
    lock_in(&directory)
}

fn lock_in(directory: &Path) -> Result<File> {
    let lock = File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags((rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK).bits() as i32)
        .open(directory.join(".sower-activation.lock"))
        .context("open activation lock")?;
    let stat = lock.metadata()?;
    ensure!(
        stat.is_file()
            && stat.uid() == rustix::process::geteuid().as_raw()
            && stat.mode() & 0o077 == 0,
        "untrusted activation lock"
    );
    lock.lock().context("lock activation")?;
    Ok(lock)
}

fn home() -> Result<PathBuf> {
    let home = PathBuf::from(std::env::var_os("HOME").context("missing HOME")?);
    ensure!(home.is_absolute(), "HOME is not absolute");
    if rustix::process::geteuid().is_root() {
        ensure!(home == Path::new("/root"), "unexpected privileged HOME");
    }
    Ok(home)
}

fn trusted_directory(directory: &Path) -> Result<()> {
    for parent in directory.ancestors() {
        let stat = fs::symlink_metadata(parent)?;
        ensure!(
            stat.is_dir() && stat.uid() == 0 && stat.mode() & 0o022 == 0,
            "untrusted profile directory: {}",
            parent.display()
        );
    }
    Ok(())
}

fn home_profile(expected_username: Option<&str>) -> Result<PathBuf> {
    let home = home()?;
    let user = std::env::var("USER").context("missing USER")?;
    let id = Command::new("id").arg("-un").output()?;
    ensure!(
        id.status.success() && std::str::from_utf8(&id.stdout)?.trim_end() == user,
        "Home Manager user does not match effective account"
    );
    ensure!(
        expected_username.is_none_or(|expected| expected == user),
        "Home Manager target does not match effective account"
    );
    let state = std::env::var_os("XDG_STATE_HOME")
        .filter(|x| !x.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".local/state"));
    ensure!(state.is_absolute(), "XDG_STATE_HOME is not absolute");
    let profiles = state.join("nix/profiles");
    let directory = if profiles.is_dir() {
        profiles
    } else {
        let nix = std::env::var_os("NIX_STATE_DIR")
            .filter(|x| !x.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/nix/var/nix"));
        ensure!(nix.is_absolute(), "NIX_STATE_DIR is not absolute");
        nix.join("profiles/per-user").join(user)
    };
    if rustix::process::geteuid().is_root() {
        trusted_directory(&directory)?;
    }
    Ok(directory.join("home-manager"))
}

pub(super) fn prune(req: &Request, keep: u64) -> Result<()> {
    let (profile, protected): (_, &[&Path]) = if req.kind == SEED_NIXOS {
        let system = Path::new(SYSTEM);
        trusted_directory(system.parent().unwrap())?;
        (
            system.to_owned(),
            &[
                Path::new("/run/current-system"),
                Path::new("/run/booted-system"),
            ],
        )
    } else {
        (home_profile(req.expected_username.as_deref())?, &[])
    };
    let stale = stale_generations(
        &profile,
        Path::new(&req.path),
        keep,
        protected,
        Path::new("/nix/store"),
    )?;
    if !stale.is_empty() {
        let result = Command::new("nix-env")
            .arg("--profile")
            .arg(profile)
            .arg("--delete-generations")
            .args(stale.iter().map(u64::to_string))
            .output()?;
        ensure!(
            result.status.success(),
            "nix-env {}: {}",
            result.status,
            String::from_utf8_lossy(&result.stderr).trim()
        );
    }
    Ok(())
}

fn generation_id(file: &OsStr, prefix: &str) -> Option<u64> {
    let digits = file.to_str()?.strip_prefix(prefix)?.strip_suffix("-link")?;
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    digits.parse().ok()
}

fn stale_generations(
    profile: &Path,
    artifact: &Path,
    keep: u64,
    protected: &[&Path],
    store: &Path,
) -> Result<Vec<u64>> {
    let directory = profile.parent().context("missing profile directory")?;
    let prefix = format!(
        "{}-",
        profile
            .file_name()
            .and_then(OsStr::to_str)
            .context("missing profile name")?
    );
    let selected_link = directory.join(fs::read_link(profile).context("read selected generation")?);
    let mut generations = BTreeMap::new();
    let mut selected = None;
    for entry in fs::read_dir(directory)? {
        let entry = entry?;
        if let Some(id) = generation_id(&entry.file_name(), &prefix) {
            ensure!(
                entry.file_type()?.is_symlink(),
                "not a generation symlink: {}",
                entry.path().display()
            );
            let target = fs::canonicalize(entry.path()).context("resolve generation")?;
            if entry.path() == selected_link {
                ensure!(
                    target == fs::canonicalize(artifact)?,
                    "selected generation differs from activated artifact"
                );
                selected = Some(id);
            }
            ensure!(
                generations.insert(id, target).is_none(),
                "duplicate generation number"
            );
        }
    }
    let selected = selected.context("selected generation not found")?;
    let mut preserve = BTreeSet::from([selected]);
    for path in protected {
        let target =
            fs::canonicalize(path).with_context(|| format!("resolve {}", path.display()))?;
        ensure!(
            target.parent() == Some(store)
                && target.is_dir()
                && target
                    .file_name()
                    .and_then(OsStr::to_str)
                    .is_some_and(|component| crate::commands::is_store_basename(component)
                        && !component.ends_with(".drv")),
            "{} does not resolve to a Nix system output",
            path.display()
        );
        if generations[&selected] != target
            && let Some((&id, _)) = generations
                .iter()
                .rev()
                .find(|(_, gen_path)| **gen_path == target)
        {
            preserve.insert(id);
        }
    }
    let mut stale = Vec::new();
    for &id in generations.keys().rev() {
        if (preserve.len() as u64) < keep {
            preserve.insert(id);
        } else if !preserve.contains(&id) {
            stale.push(id);
        }
    }
    Ok(stale)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[test]
    fn activation_lock_excludes_competitors_and_refuses_unsafe_files() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("sower-lock-{}", std::process::id()));
        fs::create_dir(&dir)?;
        let path = dir.join(".sower-activation.lock");
        let lock = lock_in(&dir)?;
        let another = File::open(&path)?;
        assert!(matches!(
            another.try_lock(),
            Err(std::fs::TryLockError::WouldBlock)
        ));
        drop(lock);
        another.try_lock()?;
        drop(another);
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644))?;
        assert!(lock_in(&dir).is_err());
        fs::remove_file(&path)?;
        symlink(dir.join("target"), &path)?;
        assert!(lock_in(&dir).is_err());
        assert!(!dir.join("target").exists());
        fs::remove_dir_all(dir)?;
        Ok(())
    }

    #[test]
    fn protects_selected_and_one_representative_per_resolved_system() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("sower-generations-{}", std::process::id()));
        fs::create_dir(&dir)?;
        let profile = dir.join("system");
        let store = dir.join("store");
        fs::create_dir(&store)?;
        let output = |name: &str| store.join(format!("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-{name}"));
        for target in ["selected", "booted", "current", "other", "outside-profile"] {
            fs::create_dir(output(target))?;
        }
        for (id, target) in [
            (1, "selected"),
            (2, "booted"),
            (3, "current"),
            (9, "other"),
            (10, "booted"),
            (11, "selected"),
            (12, "other"),
        ] {
            symlink(output(target), dir.join(format!("system-{id}-link")))?;
        }
        symlink("system-1-link", &profile)?;
        let selected = output("selected");
        let current = output("current");
        let booted = output("booted");
        let stale = |count, protected: &[&Path]| {
            stale_generations(&profile, &selected, count, protected, &store)
        };
        assert_eq!(stale(1, &[&current, &booted])?, [12, 11, 9, 2]);
        assert_eq!(stale(3, &[&selected, &booted])?, [11, 9, 3, 2]);
        assert_eq!(stale(2, &[&booted, &booted])?, [12, 11, 9, 3, 2]);
        assert_eq!(stale(2, &[&output("outside-profile")])?, [11, 10, 9, 3, 2]);
        assert!(stale(1, &[&dir.join("missing")]).is_err());
        assert!(stale(1, &[&dir]).is_err());
        assert!(stale_generations(&profile, &current, 1, &[], &store).is_err());
        fs::remove_dir_all(dir)?;
        Ok(())
    }
}
