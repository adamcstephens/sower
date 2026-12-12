use anyhow::{Context, Result, bail, ensure};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::ErrorKind;
use std::num::NonZeroUsize;
use std::os::unix::fs::MetadataExt;
use std::os::unix::process::CommandExt;
use std::path::{Component, Path, PathBuf};
use std::process::Command;

#[derive(clap::Args)]
pub struct LocalArgs {
    pub profile: PathBuf,
    pub keep: NonZeroUsize,
}

pub fn local(args: LocalArgs) -> Result<()> {
    prune(
        &args.profile,
        args.keep,
        &[],
        Path::new("/nix/store"),
        false,
    )
}

pub fn system(keep: NonZeroUsize) -> Result<()> {
    let profile = Path::new("/nix/var/nix/profiles/system");
    prune(
        profile,
        keep,
        &[
            Path::new("/run/current-system"),
            Path::new("/run/booted-system"),
        ],
        Path::new("/nix/store"),
        true,
    )
}

pub fn home_manager(username: &str, keep: NonZeroUsize, mapping: &Path) -> Result<()> {
    let homes: BTreeMap<String, PathBuf> = serde_json::from_reader(
        fs::File::open(mapping).context("cannot open configured Home Manager state homes")?,
    )
    .context("cannot parse configured Home Manager state homes")?;
    let state = homes
        .get(username)
        .context("no configured state home for account")?;
    ensure!(
        state.is_absolute(),
        "configured state home must be absolute"
    );
    let entry = Command::new("getent")
        .args(["--", "passwd", username])
        .output()?;
    ensure!(entry.status.success(), "unknown Home Manager account");
    let record = std::str::from_utf8(&entry.stdout)?.trim_end();
    let fields: Vec<_> = record.split(':').collect();
    ensure!(
        fields.len() == 7 && fields[0] == username && !record.contains('\n'),
        "invalid account record"
    );
    let uid: u32 = fields[2].parse()?;
    let gid: u32 = fields[3].parse()?;
    ensure!(
        uid != 0 && uid != u32::MAX && gid != u32::MAX,
        "unsafe Home Manager account"
    );
    // CommandExt drops supplementary groups when setting uid. No user-controlled path is opened before exec.
    let output = Command::new(std::env::current_exe()?)
        .uid(uid)
        .gid(gid)
        .env_clear()
        .env("HOME", fields[5])
        .env("USER", username)
        .args(["internal", "retain-profile"])
        .arg(state.join("nix/profiles/home-manager"))
        .arg(keep.to_string())
        .output()?;
    ensure!(
        output.status.success(),
        "Home Manager retention failed: {}",
        String::from_utf8_lossy(&output.stderr).trim()
    );
    Ok(())
}

fn prune(
    profile: &Path,
    keep: NonZeroUsize,
    protections: &[&Path],
    store: &Path,
    root_owned: bool,
) -> Result<()> {
    ensure!(
        profile.is_absolute()
            && !profile
                .components()
                .any(|c| c == std::path::Component::ParentDir),
        "invalid physical profile path"
    );
    let parent = profile.parent().context("invalid profile path")?;
    let mut dir = PathBuf::new();
    for component in parent.components() {
        dir.push(component);
        let metadata = match fs::symlink_metadata(&dir) {
            Ok(metadata) => metadata,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e).with_context(|| format!("cannot inspect {}", dir.display())),
        };
        ensure!(
            metadata.is_dir()
                && (!root_owned || (metadata.uid() == 0 && metadata.mode() & 0o022 == 0)),
            "unsafe profile directory: {}",
            dir.display()
        );
    }
    let selected = match fs::read_link(profile) {
        Ok(target) => target,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e).context("cannot read selected generation"),
    };
    let selected = parent.join(selected);
    let prefix = format!(
        "{}-",
        profile
            .file_name()
            .and_then(|name| name.to_str())
            .context("invalid profile name")?
    );
    let mut generations = BTreeMap::new();
    for entry in fs::read_dir(parent)? {
        let entry = entry?;
        let name = entry.file_name();
        let Some(digits) = name
            .to_str()
            .and_then(|s| s.strip_prefix(&prefix))
            .and_then(|s| s.strip_suffix("-link"))
        else {
            continue;
        };
        if digits.is_empty() || !digits.bytes().all(|c| c.is_ascii_digit()) {
            continue;
        }
        let number: u64 = digits.parse()?;
        let path = entry.path();
        ensure!(
            entry.file_type()?.is_symlink(),
            "generation is not a link: {}",
            path.display()
        );
        let resolved = fs::canonicalize(&path)
            .with_context(|| format!("cannot resolve generation {}", path.display()))?;
        let object = resolved
            .strip_prefix(store)
            .ok()
            .and_then(|p| p.iter().next())
            .and_then(|p| p.to_str());
        ensure!(
            object.is_some_and(super::store_object_name),
            "generation does not resolve to a Nix store output: {}",
            path.display()
        );
        ensure!(
            generations.insert(number, (path, resolved)).is_none(),
            "ambiguous generation number {number}"
        );
    }
    let (&current, (_, current_target)) = generations
        .iter()
        .find(|(_, (path, _))| path == &selected)
        .context("selector does not point to a numbered sibling")?;
    let mut protected = BTreeSet::from([current]);
    for protection in protections {
        let target = fs::canonicalize(protection)
            .with_context(|| format!("cannot resolve {}", protection.display()))?;
        if &target != current_target {
            let Some((&number, _)) = generations
                .iter()
                .rev()
                .find(|(_, (_, path))| path == &target)
            else {
                bail!("{} has no matching generation", protection.display())
            };
            protected.insert(number);
        }
    }
    for number in generations.keys().rev() {
        if protected.len() >= keep.get() {
            break;
        }
        protected.insert(*number);
    }
    let removals: BTreeSet<&Path> = generations
        .iter()
        .filter(|(number, _)| !protected.contains(number))
        .map(|(_, (path, _))| path.as_path())
        .collect();
    if removals.is_empty() {
        return Ok(());
    }
    for path in protections.iter().copied().chain(
        protected
            .iter()
            .map(|number| generations[number].0.as_path()),
    ) {
        check_link_chain(path, &mut PathBuf::new(), &removals, &mut 0)
            .with_context(|| format!("cannot safely retain {}", path.display()))?;
    }
    for path in removals {
        fs::remove_file(path).with_context(|| format!("cannot unlink {}", path.display()))?;
    }
    Ok(())
}

// realpath alone loses dependencies when a store symlink takes a detour through a profile.
fn check_link_chain(
    path: &Path,
    resolved: &mut PathBuf,
    removals: &BTreeSet<&Path>,
    followed: &mut usize,
) -> Result<()> {
    for component in path.components() {
        match component {
            Component::RootDir => *resolved = PathBuf::from("/"),
            Component::ParentDir => {
                resolved.pop();
            }
            Component::CurDir => {}
            Component::Normal(name) => {
                resolved.push(name);
                ensure!(
                    !removals.contains(resolved.as_path()),
                    "depends on deleted generation {}",
                    resolved.display()
                );
                if fs::symlink_metadata(&*resolved)?.is_symlink() {
                    *followed += 1;
                    ensure!(*followed <= 40, "too many symlink indirections");
                    let target = fs::read_link(&*resolved)?;
                    resolved.pop();
                    check_link_chain(&target, resolved, removals, followed)?;
                }
            }
            Component::Prefix(_) => bail!("invalid Unix path"),
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Profile(PathBuf);

    impl Profile {
        fn new() -> Self {
            static NEXT: AtomicUsize = AtomicUsize::new(0);
            let root = std::env::temp_dir().join(format!(
                "sower-retention-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            fs::create_dir(&root).unwrap();
            fs::create_dir(root.join("store")).unwrap();
            Self(root.canonicalize().unwrap())
        }

        fn artifact(&self, target: &str) -> PathBuf {
            self.0
                .join("store")
                .join(format!("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-{target}"))
        }

        fn generation(&self, number: u64, target: &str) {
            let target = self.artifact(target);
            fs::create_dir_all(&target).unwrap();
            symlink(target, self.0.join(format!("profile-{number}-link"))).unwrap();
        }

        fn select(&self, number: u64) {
            symlink(format!("profile-{number}-link"), self.0.join("profile")).unwrap();
        }

        fn run(&self, count: usize, protections: &[&Path]) -> Result<()> {
            prune(
                &self.0.join("profile"),
                count.try_into().unwrap(),
                protections,
                &self.0.join("store"),
                false,
            )
        }

        fn exists(&self, generation: u64) -> bool {
            fs::symlink_metadata(self.0.join(format!("profile-{generation}-link"))).is_ok()
        }
    }

    impl Drop for Profile {
        fn drop(&mut self) {
            fs::remove_dir_all(&self.0).unwrap();
        }
    }

    #[test]
    fn a_symlinked_profile_directory_cannot_redirect_retention() {
        let f = Profile::new();
        f.generation(1, "one");
        f.generation(2, "two");
        f.select(2);
        symlink(&f.0, f.0.join("elsewhere")).unwrap();
        assert!(
            prune(
                &f.0.join("elsewhere/profile"),
                1.try_into().unwrap(),
                &[],
                &f.0.join("store"),
                false
            )
            .is_err()
        );
        assert!(f.exists(1));
    }

    #[test]
    fn skip_if_removing_a_duplicate_would_break_running_link_chain() {
        let f = Profile::new();
        f.generation(1, "old");
        f.generation(2, "old");
        f.generation(3, "selected");
        f.select(3);
        let running = f.0.join("current-system");
        symlink("profile-1-link", &running).unwrap();
        assert!(f.run(1, &[&running]).is_err());
        assert!(f.exists(1) && f.exists(2) && f.exists(3));
    }

    #[test]
    fn selected_store_subpath_cannot_depend_on_a_deleted_generation() {
        let f = Profile::new();
        f.generation(1, "real");
        fs::create_dir(f.artifact("real/specialisation")).unwrap();
        symlink(f.0.join("profile-1-link"), f.artifact("alias")).unwrap();
        symlink(
            f.artifact("alias/specialisation"),
            f.0.join("profile-2-link"),
        )
        .unwrap();
        f.select(2);
        assert!(f.run(1, &[]).is_err());
        assert!(f.exists(1) && f.exists(2));

        fs::remove_file(f.artifact("alias")).unwrap();
        symlink(f.artifact("real"), f.artifact("alias")).unwrap();
        f.run(1, &[]).unwrap();
        assert!(!f.exists(1));
        assert_eq!(
            fs::canonicalize(f.0.join("profile")).unwrap(),
            f.artifact("real/specialisation")
        );
    }

    #[test]
    fn protects_selected_and_one_generation_per_running_and_booted_path() {
        let f = Profile::new();
        for (n, target) in [
            (1, "old"),
            (2, "selected"),
            (3, "booted"),
            (4, "running/specialisation"),
            (5, "selected"),
            (11, "running/specialisation"),
            (12, "booted"),
        ] {
            f.generation(n, target);
        }
        f.select(2);
        let running = f.0.join("current-system");
        let booted = f.0.join("booted-system");
        symlink(f.artifact("running/specialisation"), &running).unwrap();
        symlink(f.artifact("booted"), &booted).unwrap();
        f.run(1, &[&running, &booted]).unwrap();
        assert!(f.exists(2) && f.exists(11) && f.exists(12));
        assert!(!f.exists(1) && !f.exists(3) && !f.exists(4) && !f.exists(5));
        assert!(f.artifact("old").exists());
    }

    #[test]
    fn selected_wins_duplicates_then_fill_by_numeric_generation() {
        let f = Profile::new();
        for (n, t) in [(2, "selected"), (8, "selected"), (9, "nine"), (10, "ten")] {
            f.generation(n, t);
        }
        f.select(2);
        fs::write(f.0.join("profile-1-link.bak"), "ignored").unwrap();
        let selected = f.artifact("selected");
        f.run(2, &[&selected, &selected]).unwrap();
        assert!(f.exists(2) && f.exists(10));
        assert!(!f.exists(8) && !f.exists(9));
        assert!(f.0.join("profile-1-link.bak").is_file());
        assert_eq!(
            fs::read_link(f.0.join("profile")).unwrap(),
            Path::new("profile-2-link")
        );
    }

    #[test]
    fn missing_profile_is_a_noop_but_broken_or_unmatched_protection_skips_all() {
        let f = Profile::new();
        for n in 1..=3 {
            f.generation(n, "target");
        }
        f.run(1, &[]).unwrap();
        f.select(3);
        let other = f.0.join("other");
        assert!(f.run(1, &[&other]).is_err());
        fs::create_dir(&other).unwrap();
        assert!(f.run(1, &[&other]).is_err());
        assert!(f.exists(1) && f.exists(2) && f.exists(3));
    }

    #[test]
    fn unsafe_sibling_or_selector_never_unlinks_anything() {
        let f = Profile::new();
        f.generation(1, "one");
        f.generation(2, "two");
        f.select(3);
        assert!(f.run(1, &[]).is_err());
        let third = f.0.join("profile-3-link");
        fs::write(&third, "not a symlink").unwrap();
        assert!(f.run(1, &[]).is_err());
        fs::remove_file(&third).unwrap();
        symlink("profile-1-link", &third).unwrap();
        assert!(f.run(1, &[]).is_err());
        fs::remove_file(&third).unwrap();
        symlink(&f.0, &third).unwrap();
        assert!(f.run(1, &[]).is_err());
        assert!(f.exists(1) && f.exists(2) && f.exists(3));
    }
}
