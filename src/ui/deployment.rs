use std::io::Write;
use std::time::{Duration, Instant};

use anyhow::Result;
use indicatif::{MultiProgress, ProgressBar, ProgressStyle};

use serde::Deserialize;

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
    Log {
        sid: String,
        sequence: u64,
        output: String,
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

const TICK: Duration = Duration::from_millis(80);

pub(crate) struct Display {
    verbose: bool,
    wait: bool,
    live: Option<MultiProgress>,
    checking: Option<ProgressBar>,
    rows: Vec<Row>,
    started: Instant,
    name_width: usize,
}

struct Row {
    sid: String,
    label: String,
    state: State,
    bar: Option<ProgressBar>,
    elapsed: Duration,
    sequence: u64,
    partial: String,
}

impl Row {
    fn log(&mut self, sequence: u64, output: &str, out: &mut impl Write) -> Result<()> {
        if self.sequence.checked_add(1) != Some(sequence) {
            self.flush_line(out)?;
            writeln!(out, "{}: [some output was lost]", self.label)?;
        }
        self.sequence = sequence;
        for part in output.split_inclusive('\n') {
            let line = part.strip_suffix('\n').unwrap_or(part);
            if self.partial.is_empty() && part.ends_with('\n') {
                writeln!(out, "{}: {line}", self.label)?;
            } else {
                self.partial.push_str(line);
                // A producer need not terminate a line, even across many batches.
                if part.ends_with('\n') || self.partial.len() >= 65_536 {
                    self.flush_line(out)?;
                }
            }
        }
        Ok(())
    }

    fn flush_line(&mut self, out: &mut impl Write) -> Result<()> {
        if !self.partial.is_empty() {
            writeln!(out, "{}: {}", self.label, self.partial)?;
            self.partial.clear();
        }
        Ok(())
    }
}

fn above_rows(live: Option<&MultiProgress>, write: impl FnOnce() -> Result<()>) -> Result<()> {
    match live {
        Some(progress) => progress.suspend(write),
        None => write(),
    }
}

enum State {
    Queued,
    Deploying,
    Deployed,
    Failed(String),
}

impl State {
    fn appearance(&self) -> (&'static str, &'static str, &'static str) {
        match self {
            Self::Queued => ("Queued", "○", "dim"),
            Self::Deploying => ("Deploying", "⠋", "cyan"),
            Self::Deployed => ("Deployed", "✓", "green"),
            Self::Failed(_) => ("Failed", "✗", "red"),
        }
    }

    fn style(&self, width: usize) -> ProgressStyle {
        let (_, icon, color) = self.appearance();
        let message = match self {
            Self::Queued => "{msg:.dim}",
            Self::Deploying => "{msg:<9} {elapsed}",
            Self::Deployed | Self::Failed(_) => "{msg}",
        };
        let style = style(&format!(
            "{{spinner:.{color}}} {{prefix:<{width}.bold}} {message}"
        ));
        if matches!(self, Self::Deploying) {
            style
        } else {
            style.tick_strings(&[icon, icon])
        }
    }
}

impl Display {
    pub(crate) fn new(verbose: bool, wait: bool, interactive: bool) -> Self {
        Self {
            verbose,
            wait,
            live: interactive.then(MultiProgress::new),
            checking: None,
            rows: Vec::new(),
            started: Instant::now(),
            name_width: 0,
        }
    }

    pub(crate) fn event(&mut self, event: Progress, out: &mut impl Write) -> Result<()> {
        match event {
            Progress::Checking { request_id } => {
                self.started = Instant::now();
                if let Some(live) = &self.live {
                    let bar = live.add(ProgressBar::new_spinner());
                    bar.set_style(style("{spinner:.cyan} {msg}"));
                    if self.verbose {
                        writeln!(out, "Request: {request_id}")?;
                    }
                    bar.set_message("Checking for deployments…");
                    bar.enable_steady_tick(TICK);
                    self.checking = Some(bar);
                } else {
                    write!(out, "Checking for deployments…")?;
                    if self.verbose {
                        write!(out, " (request {request_id})")?;
                    }
                    writeln!(out)?;
                }
            }
            Progress::Current => {
                self.clear_checking();
                writeln!(out, "No new deployments to start.")?;
            }
            Progress::Queued {
                deployment_id,
                seeds,
            } => {
                self.clear_checking();
                let count = seeds.len();
                if !self.wait {
                    write!(out, "Queued {count} {}: ", seed_noun(count))?;
                    for (index, seed) in seeds.into_iter().enumerate() {
                        if index > 0 {
                            write!(out, ", ")?;
                        }
                        let (_, label) = seed_label(seed, self.verbose);
                        write!(out, "{label}")?;
                    }
                    if self.verbose {
                        write!(out, " (deployment {deployment_id})")?;
                    }
                    writeln!(out, ".")?;
                } else {
                    if self.verbose {
                        writeln!(out, "Deployment: {deployment_id}")?;
                    }
                    self.rows = seeds
                        .into_iter()
                        .map(|seed| {
                            let (sid, label) = seed_label(seed, self.verbose);
                            Row {
                                sid,
                                label,
                                state: State::Queued,
                                bar: None,
                                elapsed: Duration::ZERO,
                                sequence: 0,
                                partial: String::new(),
                            }
                        })
                        .collect();
                    if self.live.is_some() {
                        self.name_width = self
                            .rows
                            .iter()
                            .map(|row| console::measure_text_width(&row.label))
                            .max()
                            .unwrap_or(0);
                    }
                    for row in &mut self.rows {
                        if let Some(live) = &self.live {
                            let bar = live.add(ProgressBar::new_spinner());
                            bar.set_style(State::Queued.style(self.name_width));
                            bar.set_prefix(row.label.clone());
                            bar.set_message("Queued");
                            row.bar = Some(bar);
                        } else {
                            writeln!(out, "{}: Queued", row.label)?;
                        }
                    }
                }
            }
            Progress::Started { sid } => self.update(&sid, State::Deploying, out)?,
            Progress::Log {
                sid,
                sequence,
                mut output,
            } => {
                output.retain(|c| !c.is_control() || matches!(c, '\n' | '\t'));
                let row = Self::row(&mut self.rows, &sid)?;
                above_rows(self.live.as_ref(), || row.log(sequence, &output, out))?;
            }
            Progress::Succeeded { sid } => self.update(&sid, State::Deployed, out)?,
            Progress::Failed { sid, reason } => self.update(&sid, State::Failed(reason), out)?,
        }
        Ok(())
    }

    fn clear_checking(&mut self) {
        if let Some(bar) = self.checking.take() {
            bar.finish_and_clear();
        }
    }

    fn row<'a>(rows: &'a mut [Row], sid: &str) -> Result<&'a mut Row> {
        rows.iter_mut()
            .find(|row| row.sid == sid)
            .ok_or_else(|| anyhow::anyhow!("Received progress for an unqueued deployment"))
    }

    fn update(&mut self, sid: &str, state: State, out: &mut impl Write) -> Result<()> {
        let row = Self::row(&mut self.rows, sid)?;
        if !row.partial.is_empty() {
            above_rows(self.live.as_ref(), || row.flush_line(out))?;
        }
        let (status, _, _) = state.appearance();
        if let Some(bar) = &row.bar {
            bar.set_style(state.style(self.name_width));
            match &state {
                State::Deploying => {
                    bar.reset_elapsed();
                    bar.set_message(status);
                    bar.enable_steady_tick(TICK);
                }
                State::Deployed | State::Failed(_) => {
                    row.elapsed = bar.elapsed();
                    bar.finish_with_message(format!("{status:<9} {}", elapsed(row.elapsed)));
                }
                State::Queued => unreachable!(),
            }
        } else {
            writeln!(out, "{}: {status}", row.label)?;
        }
        row.state = state;
        Ok(())
    }

    pub(crate) fn finish(&mut self, code: i32, out: &mut impl Write) -> Result<()> {
        self.clear_checking();
        for row in &mut self.rows {
            if let Some(bar) = row.bar.take() {
                bar.finish_and_clear();
            }
        }
        if let Some(live) = &self.live {
            live.clear()?;
        }
        for row in &mut self.rows {
            row.flush_line(out)?;
        }
        if self.rows.is_empty() {
            return Ok(());
        }

        let mut deployed = 0;
        let mut failed = 0;
        let mut unfinished = 0;
        for row in &self.rows {
            match row.state {
                State::Deployed => deployed += 1,
                State::Failed(_) => failed += 1,
                State::Queued | State::Deploying => unfinished += 1,
            }
        }
        if self.live.is_some() {
            for row in &self.rows {
                if matches!(row.state, State::Deployed | State::Failed(_)) {
                    let (status, icon, color) = row.state.appearance();
                    let icon = console::Style::from_dotted_str(color).apply_to(icon);
                    let name = &row.label;
                    let padding = self.name_width - console::measure_text_width(name);
                    let name = console::style(name).bold();
                    writeln!(
                        out,
                        "{icon} {name}{:padding$} {status:<9} {}",
                        "",
                        elapsed(row.elapsed)
                    )?;
                }
            }
        }
        let mut parts = Vec::new();
        if deployed > 0 {
            parts.push(format!("{deployed} {} deployed", seed_noun(deployed)));
        }
        if failed > 0 {
            parts.push(format!("{failed} {} failed", seed_noun(failed)));
        }
        if unfinished > 0 {
            parts.push(format!("{unfinished} {} unfinished", seed_noun(unfinished)));
        }
        write!(out, "{}", parts.join(", "))?;
        if code == 0 && failed == 0 && unfinished == 0 {
            write!(out, " in {}", elapsed(self.started.elapsed()))?;
        } else if code != 0 && failed == 0 && unfinished == 0 {
            write!(out, " (command exited with status {code})")?;
        }
        writeln!(out, ".")?;
        for row in self.rows.drain(..) {
            if let State::Failed(reason) = row.state {
                writeln!(out, "  {}: {reason}", row.label)?;
            }
        }
        Ok(())
    }
}

fn style(template: &str) -> ProgressStyle {
    ProgressStyle::with_template(template).expect("valid progress template")
}

fn seed_noun(count: usize) -> &'static str {
    if count == 1 { "seed" } else { "seeds" }
}

fn elapsed(duration: Duration) -> String {
    let secs = duration.as_secs();
    if secs < 60 {
        format!("{secs}s")
    } else {
        format!("{}m {}s", secs / 60, secs % 60)
    }
}

fn seed_label(seed: ProgressSeed, verbose: bool) -> (String, String) {
    let label = if verbose {
        format!("{} ({} {})", seed.name, seed.seed_type, seed.sid)
    } else {
        seed.name
    };
    (seed.sid, label)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn render(verbose: bool, wait: bool, code: i32, events: Vec<Progress>) -> String {
        let mut display = Display::new(verbose, wait, false);
        let mut out = Vec::new();
        for event in events {
            display.event(event, &mut out).unwrap();
        }
        display.finish(code, &mut out).unwrap();
        String::from_utf8(out).unwrap()
    }

    fn checking() -> Progress {
        Progress::Checking {
            request_id: "request-id".into(),
        }
    }

    fn queued(names: &[&str]) -> Progress {
        Progress::Queued {
            deployment_id: "deploy-id".into(),
            seeds: names
                .iter()
                .map(|name| ProgressSeed {
                    sid: format!("{name}-id"),
                    name: (*name).into(),
                    seed_type: "package".into(),
                })
                .collect(),
        }
    }

    #[test]
    fn interrupted_stream_keeps_fragments_separate_across_gaps() {
        let log = |sequence, output: &str| Progress::Log {
            sid: "web-id".into(),
            sequence,
            output: output.into(),
        };
        let text = render(
            false,
            true,
            1,
            vec![queued(&["web"]), log(1, "before"), log(3, "\x1bafter\r")],
        );
        assert!(
            text.contains(
                "web: before\nweb: [some output was lost]\nweb: after\n1 seed unfinished."
            )
        );
    }

    #[test]
    fn pipes_show_changes_and_report_failed_and_unfinished_separately() {
        let out = render(
            false,
            true,
            1,
            vec![
                checking(),
                queued(&["web", "db", "worker"]),
                Progress::Started {
                    sid: "web-id".into(),
                },
                Progress::Succeeded {
                    sid: "web-id".into(),
                },
                Progress::Failed {
                    sid: "db-id".into(),
                    reason: "migration rejected".into(),
                },
            ],
        );
        assert_eq!(
            out,
            concat!(
                "Checking for deployments…\n",
                "web: Queued\ndb: Queued\nworker: Queued\n",
                "web: Deploying\nweb: Deployed\ndb: Failed\n",
                "1 seed deployed, 1 seed failed, 1 seed unfinished.\n  db: migration rejected\n",
            )
        );
    }

    #[test]
    fn no_wait_prints_a_receipt_without_a_completion_summary() {
        assert_eq!(
            render(false, false, 0, vec![checking(), queued(&["web"])]),
            "Checking for deployments…\nQueued 1 seed: web.\n",
        );
        assert_eq!(
            render(true, false, 0, vec![checking(), queued(&["web"])]),
            "Checking for deployments… (request request-id)\nQueued 1 seed: web (package web-id) (deployment deploy-id).\n",
        );
    }

    #[test]
    fn terminal_receipt_keeps_request_id_and_completed_row() {
        let mut display = Display::new(true, true, true);
        let mut out = Vec::new();
        for event in [
            checking(),
            queued(&["web"]),
            Progress::Started {
                sid: "web-id".into(),
            },
            Progress::Succeeded {
                sid: "web-id".into(),
            },
        ] {
            display.event(event, &mut out).unwrap();
        }
        display.finish(0, &mut out).unwrap();
        let out = String::from_utf8(out).unwrap();
        let out = console::strip_ansi_codes(&out);
        let mut lines = out.lines();
        assert_eq!(lines.next(), Some("Request: request-id"));
        assert_eq!(lines.next(), Some("Deployment: deploy-id"));
        let row = lines.next().unwrap();
        assert!(row.starts_with("✓ web (package web-id) Deployed  "));
        assert!(row.ends_with('s'));
        let summary = lines.next().unwrap();
        assert!(summary.starts_with("1 seed deployed in "));
        assert!(summary.ends_with("s."));
        assert_eq!(lines.next(), None);
    }

    #[test]
    fn current_does_not_print_a_completion_summary() {
        assert_eq!(
            render(false, true, 0, vec![checking(), Progress::Current]),
            "Checking for deployments…\nNo new deployments to start.\n",
        );
    }
}
