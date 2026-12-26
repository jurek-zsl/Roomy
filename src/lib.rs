//! Roomy: finds space you can free, explains it, and says how to
//! clean it. This crate only scans. It never deletes anything.

pub mod clean;
pub mod finders;
pub mod inspect;
pub mod json;
pub mod known;
pub mod map;
pub mod packages;
pub mod report;
pub mod rules;
pub mod scan;
pub mod size;
pub mod uninstall;
pub mod verify;

use rayon::prelude::*;
use rules::{Risk, Rule};
use serde::Serialize;
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use verify::{Env, Status};

#[derive(Debug, Clone, Serialize)]
pub struct Finding {
    pub rule: String,
    pub category: String,
    pub risk: Risk,
    pub status: Status,
    pub reason: Option<String>,
    pub path: PathBuf,
    pub bytes_on_disk: u64,
    pub bytes_freed: u64,
    pub files: u64,
    pub clean: Option<String>,
    pub explain: String,
    /// Context a finder added ("Last opened 7 months ago.").
    pub detail: Option<String>,
    /// A name for this one item, set by finders ("iOS 27.2 Simulator runtime").
    pub label: Option<String>,
}

impl Finding {
    /// Where the report puts this finding.
    pub fn section(&self) -> Section {
        match (self.status, self.risk) {
            (Status::Blocked, _) => Section::Blocked,
            (Status::Review, _) | (_, Risk::Review) => Section::Review,
            _ => Section::SafeNow,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Section {
    SafeNow,
    Review,
    Blocked,
}

pub struct ScanOptions {
    pub home: PathBuf,
    pub rules: Vec<Rule>,
    pub walk: scan::WalkOptions,
    /// Where apps are installed (`/Applications`). Also where Xcode is looked for.
    pub apps_dir: PathBuf,
}

const MB: u64 = 1_000_000;

/// Run every finder rule. Simulator finders only run when Xcode is installed.
fn finder_candidates(opts: &ScanOptions, repos: &[PathBuf], env: &Env) -> Vec<scan::Candidate> {
    use finders::*;
    let now = std::time::SystemTime::now();
    let xcode = has_xcode(&opts.apps_dir);
    let devices = std::sync::OnceLock::new();
    let devices = || {
        devices.get_or_init(|| {
            if xcode {
                simctl(&["list", "devices", "-j"]).unwrap_or_default()
            } else {
                String::new()
            }
        })
    };
    let mut out = Vec::new();
    for (i, r) in opts.rules.iter().enumerate() {
        let rules::Target::Finder {
            kind,
            idle_days,
            min_mb,
        } = r.target
        else {
            continue;
        };
        let found = match kind {
            rules::FinderKind::UnusedApps => {
                unused_apps(&opts.apps_dir, &spotlight_usage, env, now, idle_days)
            }
            rules::FinderKind::StaleProjects => stale_projects(repos, now, idle_days),
            rules::FinderKind::GitGarbage => git_garbage(repos, min_mb * MB),
            rules::FinderKind::SimulatorRuntimes if xcode => simulator_runtimes(
                &simctl(&["runtime", "list", "-j"]).unwrap_or_default(),
                devices(),
                now,
                idle_days,
            ),
            rules::FinderKind::SimulatorDevices if xcode => unavailable_simulators(devices()),
            rules::FinderKind::LargeFiles => {
                large_files(&opts.home, &spotlight_usage, now, idle_days, min_mb * MB)
            }
            // Only where the tool's own uninstall command works: its active folder.
            rules::FinderKind::UnusedNpmTools => match tool_output("npm", &["root", "-g"]) {
                Some(root) => {
                    unused_tools(&npm_tools(Path::new(&root)), env, now, idle_days, created)
                }
                None => Vec::new(),
            },
            rules::FinderKind::UnusedUvTools => match tool_output("uv", &["tool", "dir"]) {
                Some(dir) => unused_tools(&uv_tools(Path::new(&dir)), env, now, idle_days, created),
                None => Vec::new(),
            },
            rules::FinderKind::UnusedPipxTools => {
                match tool_output("pipx", &["environment", "--value", "PIPX_LOCAL_VENVS"]) {
                    Some(dir) => {
                        unused_tools(&pipx_tools(Path::new(&dir)), env, now, idle_days, created)
                    }
                    None => Vec::new(),
                }
            }
            rules::FinderKind::AppCaches => app_caches(
                &opts.home.join("Library/Caches"),
                &claimed_caches(&opts.rules, i),
                env.catalog
                    .get_or_init(|| known::Catalog::standard(&opts.home)),
                env,
                min_mb * MB,
            ),
            rules::FinderKind::PythonEnvs => {
                python_envs(&opts.home, env, now, idle_days, min_mb * MB)
            }
            rules::FinderKind::RustDocs => rust_docs(&opts.home),
            _ => Vec::new(),
        };
        out.extend(found.into_iter().map(|f| scan::Candidate {
            rule: i,
            path: f.path.clone(),
            found: Some(f),
        }));
    }
    out
}

/// The rule that lists known folders, and its size limit in MB.
fn known_rule(opts: &ScanOptions) -> Option<(usize, u64)> {
    opts.rules
        .iter()
        .enumerate()
        .find_map(|(i, r)| match r.target {
            rules::Target::Finder {
                kind: rules::FinderKind::KnownFolders,
                min_mb,
                ..
            } => Some((i, min_mb)),
            _ => None,
        })
}

/// The known folders on this disk that are worth removing.
fn known_on_disk(opts: &ScanOptions, env: &Env) -> Vec<(PathBuf, known::Known)> {
    if known_rule(opts).is_none() {
        return Vec::new();
    }
    env.catalog
        .get_or_init(|| known::Catalog::standard(&opts.home))
        .removable_folders(&opts.home, rules::user_tmp_root().as_deref())
}

/// The ones that nothing in `others` covers.
fn known_candidates(
    opts: &ScanOptions,
    folders: Vec<(PathBuf, known::Known)>,
    others: &[scan::Candidate],
    env: &Env,
) -> Vec<scan::Candidate> {
    let Some((i, min_mb)) = known_rule(opts) else {
        return Vec::new();
    };
    let taken: Vec<PathBuf> = others.iter().map(|c| c.path.clone()).collect();
    finders::known_folders(folders, &taken, &opts.home, env, min_mb * MB)
        .into_iter()
        .map(|f| scan::Candidate {
            rule: i,
            path: f.path.clone(),
            found: Some(f),
        })
        .collect()
}

/// Folders in ~/Library/Caches other rules take care of, as name patterns:
/// `~/Library/Caches/Homebrew/downloads` claims `Homebrew`.
pub fn claimed_caches(rules: &[Rule], except: usize) -> Vec<glob::Pattern> {
    rules
        .iter()
        .enumerate()
        .filter(|(i, _)| *i != except)
        .filter_map(|(_, r)| match &r.target {
            rules::Target::Paths { patterns, .. } => Some(patterns),
            _ => None,
        })
        .flatten()
        .filter_map(|p| p.strip_prefix("~/Library/Caches/")?.split('/').next())
        .filter_map(|first| glob::Pattern::new(first).ok())
        .collect()
}

/// The first line a tool prints, if it's installed and succeeds.
pub fn tool_output(program: &str, args: &[&str]) -> Option<String> {
    let out = std::process::Command::new(program)
        .args(args)
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    let line = String::from_utf8_lossy(&out.stdout)
        .lines()
        .next()?
        .trim()
        .to_string();
    (out.status.success() && !line.is_empty()).then_some(line)
}

/// Find, measure and check everything. Sorted biggest first.
pub fn run(opts: &ScanOptions) -> Vec<Finding> {
    let env = Env::capture();
    env.warm(&opts.home);
    let wants_repos = opts.rules.iter().any(|r| {
        matches!(
            r.target,
            rules::Target::Finder {
                kind: rules::FinderKind::StaleProjects | rules::FinderKind::GitGarbage,
                ..
            }
        )
    });
    let (mut cands, folders) = rayon::join(
        || {
            let mut cands = scan::path_candidates(&opts.rules, &opts.home);
            let walked = scan::walk_projects(&opts.rules, &opts.walk, wants_repos);
            cands.extend(walked.candidates);
            cands.extend(finder_candidates(opts, &walked.repos, &env));
            cands
        },
        || known_on_disk(opts, &env),
    );
    let mut seen = HashSet::new();
    cands.retain(|c| seen.insert(c.path.clone()));
    let known = known_candidates(opts, folders, &cands, &env);
    cands.extend(known);

    let mut findings: Vec<Finding> = cands
        .par_iter()
        .map(|c| {
            let r = &opts.rules[c.rule];
            let found = c.found.as_ref();
            let size = match found.map(|f| (f.size, f.bytes)) {
                Some((Some(size), _)) => size,
                Some((None, Some(b))) => size::Size {
                    on_disk: b,
                    freed: b,
                    files: 0,
                },
                _ => size::measure(&c.path),
            };
            let mut verdict = verify::verify(&r.checks, &c.path, &env, &opts.home);
            if let Some(why) = found.and_then(|f| f.blocked.clone()) {
                verdict = verify::Verdict {
                    status: Status::Blocked,
                    reason: Some(why),
                };
            }
            Finding {
                rule: r.id.clone(),
                category: r.category.clone(),
                risk: r.risk,
                status: verdict.status,
                reason: verdict.reason,
                path: c.path.clone(),
                bytes_on_disk: size.on_disk,
                bytes_freed: size.freed,
                files: size.files,
                clean: r
                    .clean
                    .as_deref()
                    .map(|t| fill_command_id(t, &c.path, found.and_then(|f| f.id.as_deref()))),
                explain: r.explain.clone(),
                detail: found.and_then(|f| f.detail.clone()),
                label: found.and_then(|f| f.label.clone()),
            }
        })
        .filter(|f| f.bytes_on_disk > 0 && f.bytes_on_disk >= smallest(&opts.rules, &f.rule))
        .collect();
    subtract_nested(&mut findings, &opts.rules);
    fold_parts(&mut findings, &opts.rules);
    findings.sort_by(|a, b| b.bytes_freed.cmp(&a.bytes_freed).then(a.path.cmp(&b.path)));
    findings
}

/// A path rule's `min_mb`: finds smaller than this aren't worth listing.
fn smallest(rules: &[Rule], id: &str) -> u64 {
    rules
        .iter()
        .find(|r| r.id == id)
        .and_then(|r| match r.target {
            rules::Target::Paths { min_mb, .. } => min_mb,
            _ => None,
        })
        .map_or(0, |m| m * MB)
}

/// A whole stale project also holds its build folders, which are listed on
/// their own. Count those bytes once: the project shows only the rest.
pub fn subtract_nested(findings: &mut [Finding], rules: &[Rule]) {
    let stale: HashSet<&str> = rules
        .iter()
        .filter(|r| {
            matches!(
                r.target,
                rules::Target::Finder {
                    kind: rules::FinderKind::StaleProjects,
                    ..
                }
            )
        })
        .map(|r| r.id.as_str())
        .collect();
    for i in 0..findings.len() {
        if !stale.contains(findings[i].rule.as_str()) {
            continue;
        }
        let (mut freed, mut disk, mut n) = (0, 0, 0);
        for (j, f) in findings.iter().enumerate() {
            if j != i && f.path.starts_with(&findings[i].path) {
                freed += f.bytes_freed;
                disk += f.bytes_on_disk;
                n += 1;
            }
        }
        if n > 0 {
            let p = &mut findings[i];
            p.bytes_freed = p.bytes_freed.saturating_sub(freed);
            p.bytes_on_disk = p.bytes_on_disk.saturating_sub(disk);
            let what = if n == 1 {
                "build folder (".to_string()
            } else {
                format!("{n} build folders (")
            };
            let verb = if n == 1 { "is" } else { "are" };
            let d = p.detail.get_or_insert_default();
            d.push_str(&format!(
                " Its {what}{}) {verb} listed separately.",
                report::human_bytes(freed)
            ));
        }
    }
}

/// Some rules list the parts of a folder another rule takes whole (the
/// packages in uv's cache). When the whole folder can be cleaned now, the
/// parts are dropped: cleaning it takes them too. When it can't (a lock is
/// held), the parts that can go are listed on their own, and the folder
/// shows only the rest, so nothing is counted twice.
pub fn fold_parts(findings: &mut Vec<Finding>, rules: &[Rule]) {
    let stale: HashSet<&str> = rules
        .iter()
        .filter(|r| {
            matches!(
                r.target,
                rules::Target::Finder {
                    kind: rules::FinderKind::StaleProjects,
                    ..
                }
            )
        })
        .map(|r| r.id.as_str())
        .collect();
    let parents: Vec<usize> = (0..findings.len())
        .filter(|&i| !stale.contains(findings[i].rule.as_str()))
        .filter(|&i| {
            findings
                .iter()
                .any(|f| f.path != findings[i].path && f.path.starts_with(&findings[i].path))
        })
        .collect();
    let mut drop = vec![false; findings.len()];
    for &i in &parents {
        let whole_ready = findings[i].status == Status::Ready;
        let (mut freed, mut disk, mut n) = (0, 0, 0);
        for (j, f) in findings.iter().enumerate() {
            if j != i && f.path != findings[i].path && f.path.starts_with(&findings[i].path) {
                if whole_ready {
                    drop[j] = true;
                } else if f.status == Status::Ready {
                    freed += f.bytes_freed;
                    disk += f.bytes_on_disk;
                    n += 1;
                } else {
                    drop[j] = true;
                }
            }
        }
        if n > 0 {
            let p = &mut findings[i];
            p.bytes_freed = p.bytes_freed.saturating_sub(freed);
            p.bytes_on_disk = p.bytes_on_disk.saturating_sub(disk);
            let what = if n == 1 {
                "part not in use (".to_string()
            } else {
                format!("parts not in use (")
            };
            let verb = if n == 1 {
                "can go now and is"
            } else {
                "can go now and are"
            };
            let d = p.detail.get_or_insert_default();
            if !d.is_empty() {
                d.push(' ');
            }
            d.push_str(&format!(
                "{n} {what}{}) {verb} listed separately.",
                report::human_bytes(freed)
            ));
        }
    }
    let mut k = 0;
    findings.retain(|_| {
        k += 1;
        !drop[k - 1]
    });
}

/// Where developer tools usually live. An app opened from Finder only gets
/// macOS's short PATH, so `brew`, `npm` or `uv` wouldn't be found.
pub fn full_path(current: &str, home: &Path) -> String {
    let mut dirs: Vec<PathBuf> = std::env::split_paths(current).collect();
    let extra = [
        home.join(".local/bin"),
        home.join(".cargo/bin"),
        home.join(".bun/bin"),
        home.join(".volta/bin"),
        home.join(".npm-global/bin"),
        home.join("go/bin"),
        home.join(".deno/bin"),
        PathBuf::from("/opt/homebrew/bin"),
        PathBuf::from("/opt/homebrew/sbin"),
        PathBuf::from("/usr/local/bin"),
        PathBuf::from("/usr/bin"),
        PathBuf::from("/bin"),
        PathBuf::from("/usr/sbin"),
        PathBuf::from("/sbin"),
    ];
    for d in extra {
        if !dirs.contains(&d) {
            dirs.push(d);
        }
    }
    std::env::join_paths(dirs)
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|_| current.to_string())
}

/// Fill `{path}` and `{parent}` in a clean command, shell-quoted.
pub fn fill_command(template: &str, path: &Path) -> String {
    fill_command_id(template, path, None)
}

/// Like `fill_command`, also filling `{id}` (a finder's id, like a simulator's UDID).
pub fn fill_command_id(template: &str, path: &Path, id: Option<&str>) -> String {
    let parent = path.parent().unwrap_or(Path::new("/"));
    let mut s = template
        .replace("{path}", &shell_quote(path))
        .replace("{parent}", &shell_quote(parent));
    if let Some(id) = id {
        s = s.replace("{id}", &shell_quote(Path::new(id)));
    }
    s
}

fn shell_quote(p: &Path) -> String {
    let s = p.to_string_lossy();
    if s.chars()
        .all(|c| c.is_ascii_alphanumeric() || "/._-~+@".contains(c))
    {
        s.into_owned()
    } else {
        format!("'{}'", s.replace('\'', r"'\''"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn other_rules_claim_their_cache_folders() {
        let rules = rules::parse_rules(
            r#"
[[rule]]
id = "brew"
category = "c"
risk = "safe"
explain = "e"
match = { path = "~/Library/Caches/Homebrew/downloads" }

[[rule]]
id = "updaters"
category = "c"
risk = "safe"
explain = "e"
match = { path = ["~/Library/Caches/*-updater", "~/.npm/_cacache"] }

[[rule]]
id = "caches"
category = "c"
risk = "safe"
explain = "e"
match = { finder = "app-caches", min_mb = 1 }
"#,
        )
        .unwrap();
        let c = claimed_caches(&rules, 2);
        let hit = |n: &str| c.iter().any(|p| p.matches(n));
        assert!(hit("Homebrew") && hit("notion-updater"));
        assert!(!hit("com.spotify.client") && !hit(".npm"));
    }

    #[test]
    fn path_gets_the_usual_tool_folders() {
        let p = full_path("/usr/bin:/bin", Path::new("/Users/me"));
        assert!(
            p.starts_with("/usr/bin:/bin:"),
            "what was there stays first"
        );
        assert!(p.contains("/Users/me/.local/bin") && p.contains("/opt/homebrew/bin"));
        assert_eq!(p.matches("/usr/bin").count(), 1, "no duplicates");
    }

    #[test]
    fn fills_and_quotes_commands() {
        let p = Path::new("/Users/me/My Code/app/target");
        assert_eq!(
            fill_command("cargo clean --manifest-path {parent}/Cargo.toml", p),
            "cargo clean --manifest-path '/Users/me/My Code/app'/Cargo.toml"
        );
        assert_eq!(
            fill_command("rm -rf {path}", Path::new("/a/b")),
            "rm -rf /a/b"
        );
        assert_eq!(
            fill_command("rm -rf {path}", Path::new("/it's")),
            r"rm -rf '/it'\''s'"
        );
        assert_eq!(
            fill_command_id("xcrun simctl delete {id}", Path::new("/x"), Some("AB-12")),
            "xcrun simctl delete AB-12"
        );
        assert_eq!(
            fill_command_id("x {id}", Path::new("/x"), Some("a b")),
            "x 'a b'"
        );
    }

    fn f(rule: &str, path: &str, bytes: u64) -> Finding {
        Finding {
            rule: rule.into(),
            category: "c".into(),
            risk: Risk::Review,
            status: Status::Ready,
            reason: None,
            path: path.into(),
            bytes_on_disk: bytes,
            bytes_freed: bytes,
            files: 1,
            clean: None,
            explain: String::new(),
            detail: Some("Last commit 1 year ago.".into()),
            label: None,
        }
    }

    #[test]
    fn parts_of_a_blocked_cache_are_counted_once() {
        let mut whole = f("uv-cache", "/h/.cache/uv", 3_000);
        whole.status = Status::Blocked;
        whole.detail = None;
        let mut busy = f("uv-cache-part", "/h/.cache/uv/archive-v0/run", 500);
        busy.status = Status::Blocked;
        let mut v = vec![
            whole,
            f("uv-cache-part", "/h/.cache/uv/archive-v0/a", 1_000),
            busy,
            f("npm-cache", "/h/.npm/_cacache", 70),
        ];
        fold_parts(&mut v, &[]);
        let paths: Vec<_> = v.iter().map(|f| f.path.to_str().unwrap()).collect();
        assert_eq!(
            paths,
            [
                "/h/.cache/uv",
                "/h/.cache/uv/archive-v0/a",
                "/h/.npm/_cacache"
            ]
        );
        assert_eq!(v[0].bytes_freed, 2_000);
        assert_eq!(
            v[0].detail.as_deref(),
            Some("1 part not in use (1 KB) can go now and is listed separately.")
        );

        // A free cache is cleaned whole: its parts aren't listed.
        let mut v = vec![
            f("uv-cache", "/h/.cache/uv", 3_000),
            f("uv-cache-part", "/h/.cache/uv/archive-v0/a", 1_000),
        ];
        fold_parts(&mut v, &[]);
        assert_eq!(v.len(), 1);
        assert_eq!(v[0].bytes_freed, 3_000);
    }

    #[test]
    fn path_rules_leave_out_tiny_finds() {
        let home = tempfile::tempdir().unwrap();
        for (name, bytes) in [("big", 2 * MB), ("tiny", 10)] {
            let d = home.path().join("shots").join(name);
            std::fs::create_dir_all(&d).unwrap();
            std::fs::write(d.join("a.png"), vec![1u8; bytes as usize]).unwrap();
        }
        let rules = rules::parse_rules(
            r#"
[[rule]]
id = "shots"
category = "c"
risk = "review"
explain = "e"
match = { path = "~/shots/*", min_mb = 1 }
"#,
        )
        .unwrap();
        let found = run(&ScanOptions {
            home: home.path().into(),
            rules,
            walk: scan::WalkOptions {
                roots: vec![],
                skip: vec![],
                skip_hidden_top: false,
            },
            apps_dir: home.path().join("Applications"),
        });
        assert_eq!(
            found.iter().map(|f| f.path.clone()).collect::<Vec<_>>(),
            [home.path().join("shots/big")]
        );
    }

    #[test]
    fn stale_projects_count_build_folders_once() {
        let rules = rules::parse_rules(
            r#"
[[rule]]
id = "stale"
category = "c"
risk = "review"
explain = "e"
match = { finder = "stale-projects", idle_days = 1 }
"#,
        )
        .unwrap();
        let mut v = vec![
            f("stale", "/h/code/old", 5_000_000_000),
            f("node-modules", "/h/code/old/node_modules", 3_000_000_000),
            f("node-modules", "/h/code/older/node_modules", 1_000_000_000),
        ];
        subtract_nested(&mut v, &rules);
        assert_eq!(v[0].bytes_freed, 2_000_000_000);
        assert_eq!(
            v[0].detail.as_deref(),
            Some("Last commit 1 year ago. Its build folder (3.0 GB) is listed separately.")
        );
        assert_eq!(v[2].bytes_freed, 1_000_000_000);
    }
}
