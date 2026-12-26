//! The space map: where the disk actually goes, folder by folder, and how
//! much of each folder the rules can free. Big folders no rule explains are
//! where a person (or later, an AI) should look next.

use crate::Finding;
use rayon::prelude::*;
use serde::Serialize;
use std::collections::HashSet;
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Kind {
    Folder,
    /// An app or a library bundle: counted, but not opened up.
    Bundle,
    /// Your own files (Documents, Photos, iCloud Drive): shown, never suggested.
    Personal,
    /// One big file, shown on its own.
    File,
    /// The files sitting directly in a folder, added up.
    Files,
    /// The smaller folders of a parent, added up.
    Other,
    /// macOS didn't let us look inside.
    Unreadable,
}

#[derive(Debug, Clone, Serialize)]
pub struct Node {
    pub path: PathBuf,
    pub name: String,
    pub kind: Kind,
    /// Space on disk (shared clone blocks counted fully, hard links once).
    pub bytes: u64,
    /// How much of this the scan can free.
    pub cleanable: u64,
    /// What Roomy's list of known folders says this is.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub known: Option<crate::known::Known>,
    pub children: Vec<Node>,
}

#[derive(Debug, Clone)]
pub struct MapOptions {
    /// Folders below this depth are counted, not listed.
    pub max_depth: usize,
    /// Folders smaller than this are added up into "Other".
    pub min_bytes: u64,
    /// At most this many folders listed per parent.
    pub max_children: usize,
    /// Files at least this big go on the list of largest files.
    pub large_min_bytes: u64,
    /// How many largest files to keep.
    pub large_limit: usize,
    pub home: PathBuf,
}

impl MapOptions {
    pub fn new(home: &Path) -> MapOptions {
        MapOptions {
            max_depth: 8,
            min_bytes: 50_000_000,
            max_children: 30,
            large_min_bytes: 100_000_000,
            large_limit: 200,
            home: home.to_path_buf(),
        }
    }
}

/// One of the biggest files on the mapped disk.
#[derive(Debug, Clone, Serialize)]
pub struct LargeFile {
    pub path: PathBuf,
    /// Space on disk, counted like the map counts it.
    pub bytes: u64,
    /// Last changed, in seconds since 1970.
    pub modified: u64,
    /// How much of it the scan can free (a finding at it or around it).
    pub cleanable: u64,
    /// What Roomy's list of known folders says its folder is.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub known: Option<crate::known::Known>,
}

/// (bytes, path, modified), smallest first so the heap drops it.
type Big = std::cmp::Reverse<(u64, PathBuf, u64)>;

#[derive(Debug, Serialize)]
pub struct MapDocument {
    pub total_bytes: Option<u64>,
    pub used_bytes: Option<u64>,
    pub free_bytes: Option<u64>,
    /// Space the map's folders add up to.
    pub mapped_bytes: u64,
    pub cleanable_bytes: u64,
    pub elapsed_ms: u64,
    pub roots: Vec<Node>,
    /// The biggest files, biggest first.
    pub large_files: Vec<LargeFile>,
}

const BUNDLE_SUFFIX: &[&str] = &[
    ".app",
    ".photoslibrary",
    ".musiclibrary",
    ".tvlibrary",
    ".fcpbundle",
    ".framework",
    ".xcarchive",
    ".bundle",
    ".imovielibrary",
    ".photoslibrary",
];

/// Everything on the Mac that isn't the sealed, read-only system: users,
/// apps, /Library, /private, /opt, /usr/local. macOS shows it merged into `/`.
pub const DATA_VOLUME: &str = "/System/Volumes/Data";

/// Map the Data volume when there is one: the whole disk, each byte once.
pub fn disk_roots(has_data_volume: bool) -> Vec<PathBuf> {
    if has_data_volume {
        vec![PathBuf::from(DATA_VOLUME)]
    } else {
        vec![]
    }
}

/// The path as you see it: `/System/Volumes/Data/Users` is `/Users`.
fn shown(path: &Path) -> PathBuf {
    match path.strip_prefix(DATA_VOLUME) {
        Ok(rest) => Path::new("/").join(rest),
        Err(_) => path.to_path_buf(),
    }
}

/// Give the map the paths you see, so they match the scan's and open in Finder.
pub fn rebase(node: &mut Node) {
    if node.path == Path::new(DATA_VOLUME) && node.name == DATA_VOLUME {
        node.name = "/".into();
    }
    node.path = shown(&node.path);
    for c in &mut node.children {
        rebase(c);
    }
}

fn kind_of(path: &Path, name: &str, home: &Path) -> Kind {
    let path = &shown(path);
    if BUNDLE_SUFFIX.iter().any(|s| name.ends_with(s)) {
        return if name.ends_with("library") {
            Kind::Personal
        } else {
            Kind::Bundle
        };
    }
    let personal = [
        "Documents",
        "Desktop",
        "Pictures",
        "Movies",
        "Music",
        "Library/Mobile Documents",
        "Library/Mail",
        "Library/Messages",
    ];
    if personal.iter().any(|p| *path == home.join(p)) {
        Kind::Personal
    } else {
        Kind::Folder
    }
}

struct Walk<'a> {
    opts: &'a MapOptions,
    dev: u64,
    /// (dev, inode) of files with more than one name, counted once.
    links: Mutex<HashSet<(u64, u64)>>,
    /// The largest files seen so far, at most `large_limit`.
    large: Mutex<std::collections::BinaryHeap<Big>>,
}

/// Map one folder (a root).
pub fn map_root(root: &Path, opts: &MapOptions) -> Option<Node> {
    map_root_with_files(root, opts).map(|(n, _)| n)
}

/// Map one folder, and list its largest files (unsorted).
fn map_root_with_files(root: &Path, opts: &MapOptions) -> Option<(Node, Vec<(u64, PathBuf, u64)>)> {
    let md = fs::metadata(root).ok()?;
    if !md.is_dir() {
        return None;
    }
    let w = Walk {
        opts,
        dev: md.dev(),
        links: Mutex::new(HashSet::new()),
        large: Mutex::new(Default::default()),
    };
    let name = root.to_string_lossy().into_owned();
    let node = w.node(root, name, 0);
    let large = w
        .large
        .into_inner()
        .unwrap()
        .into_iter()
        .map(|r| r.0)
        .collect();
    Some((node, large))
}

/// Apps and libraries: counted whole, never opened up or searched for files.
fn sealed(kind: Kind, name: &str) -> bool {
    kind == Kind::Bundle || (kind == Kind::Personal && name.ends_with("library"))
}

impl Walk<'_> {
    /// Keep a file on the largest-files list if it's among the biggest.
    fn offer(&self, path: PathBuf, bytes: u64, md: &fs::Metadata) {
        if bytes < self.opts.large_min_bytes || self.opts.large_limit == 0 {
            return;
        }
        // Already in the Trash: emptying it frees them, not trashing them again.
        let shown_path = shown(&path);
        if shown_path.starts_with(self.opts.home.join(".Trash"))
            || shown_path.components().any(|c| c.as_os_str() == ".Trashes")
        {
            return;
        }
        let mut heap = self.large.lock().unwrap();
        if heap.len() >= self.opts.large_limit && heap.peek().is_some_and(|m| m.0.0 >= bytes) {
            return;
        }
        heap.push(std::cmp::Reverse((bytes, path, md.mtime().max(0) as u64)));
        if heap.len() > self.opts.large_limit {
            heap.pop();
        }
    }

    fn file_bytes(&self, md: &fs::Metadata) -> u64 {
        if md.nlink() > 1 && !self.links.lock().unwrap().insert((md.dev(), md.ino())) {
            return 0;
        }
        md.blocks() * 512
    }

    fn node(&self, path: &Path, name: String, depth: usize) -> Node {
        let kind = kind_of(path, &name, &self.opts.home);
        let Ok(rd) = fs::read_dir(path) else {
            return Node {
                path: path.to_path_buf(),
                name,
                kind: Kind::Unreadable,
                bytes: 0,
                cleanable: 0,
                known: None,
                children: vec![],
            };
        };
        // Files below the cutoff, added up; big ones may get their own block.
        let open = !sealed(kind, &name);
        let mut files = 0u64;
        let mut big = Vec::new();
        let mut dirs = Vec::new();
        for e in rd.flatten() {
            let Ok(md) = e.metadata() else { continue };
            if md.is_dir() {
                if md.dev() == self.dev {
                    dirs.push(e.file_name().to_string_lossy().into_owned());
                }
            } else {
                let b = self.file_bytes(&md);
                if open {
                    self.offer(e.path(), b, &md);
                }
                if b >= self.opts.min_bytes {
                    big.push((e.file_name().to_string_lossy().into_owned(), b));
                } else {
                    files += b;
                }
            }
        }
        let list = open && depth < self.opts.max_depth;
        let mut children: Vec<Node> = dirs
            .par_iter()
            .map(|d| {
                let p = path.join(d);
                if list {
                    self.node(&p, d.clone(), depth + 1)
                } else {
                    self.total(&p, d.clone(), open)
                }
            })
            .collect();
        let bytes = files
            + big.iter().map(|(_, b)| b).sum::<u64>()
            + children.iter().map(|c| c.bytes).sum::<u64>();
        if !list {
            children.clear();
        } else {
            let (locked, mut readable): (Vec<Node>, Vec<Node>) = children
                .into_iter()
                .partition(|c| c.kind == Kind::Unreadable);
            readable.extend(big.into_iter().map(|(n, b)| Node {
                path: path.join(&n),
                name: n,
                kind: Kind::File,
                bytes: b,
                cleanable: 0,
                known: None,
                children: vec![],
            }));
            readable.sort_by(|a, b| b.bytes.cmp(&a.bytes).then(a.name.cmp(&b.name)));
            children = readable;
            let keep = children
                .iter()
                .take_while(|c| c.bytes >= self.opts.min_bytes)
                .count()
                .min(self.opts.max_children);
            let rest: u64 = children.drain(keep..).map(|c| c.bytes).sum();
            if files >= self.opts.min_bytes {
                children.push(self.leaf(path, "Files here", Kind::Files, files));
            }
            let small_files = if files >= self.opts.min_bytes {
                0
            } else {
                files
            };
            if rest + small_files > 0 {
                children.push(self.leaf(path, "Smaller items", Kind::Other, rest + small_files));
            }
            children.sort_by(|a, b| b.bytes.cmp(&a.bytes));
            children.extend(locked);
        }
        Node {
            path: path.to_path_buf(),
            name,
            kind,
            bytes,
            cleanable: 0,
            known: None,
            children,
        }
    }

    fn leaf(&self, parent: &Path, name: &str, kind: Kind, bytes: u64) -> Node {
        Node {
            path: parent.to_path_buf(),
            name: name.into(),
            kind,
            bytes,
            cleanable: 0,
            known: None,
            children: vec![],
        }
    }

    /// Just the size of a folder, no tree.
    /// `search`: look for largest files (not inside an app or library).
    fn total(&self, path: &Path, name: String, search: bool) -> Node {
        let leaf = path.file_name().map(|n| n.to_string_lossy().into_owned());
        let leaf = leaf.unwrap_or_default();
        let search = search && !sealed(kind_of(path, &leaf, &self.opts.home), &leaf);
        let mut stack = vec![(path.to_path_buf(), search)];
        let mut bytes = 0;
        let mut readable = true;
        while let Some((dir, search)) = stack.pop() {
            let Ok(rd) = fs::read_dir(&dir) else {
                readable &= dir != path;
                continue;
            };
            let subdirs: Vec<(PathBuf, bool)> = rd
                .flatten()
                .filter_map(|e| {
                    let md = e.metadata().ok()?;
                    if md.is_dir() {
                        if md.dev() != self.dev {
                            return None;
                        }
                        let n = e.file_name().to_string_lossy().into_owned();
                        let p = e.path();
                        let s = search && !sealed(kind_of(&p, &n, &self.opts.home), &n);
                        Some((p, s))
                    } else {
                        let b = self.file_bytes(&md);
                        bytes += b;
                        if search {
                            self.offer(e.path(), b, &md);
                        }
                        None
                    }
                })
                .collect();
            if subdirs.len() > 8 {
                bytes += subdirs
                    .par_iter()
                    .map(|(d, s)| self.total(d, String::new(), *s).bytes)
                    .sum::<u64>();
            } else {
                stack.extend(subdirs);
            }
        }
        let kind = if readable {
            kind_of(path, &name, &self.opts.home)
        } else {
            Kind::Unreadable
        };
        Node {
            path: path.to_path_buf(),
            name,
            kind,
            bytes,
            cleanable: 0,
            known: None,
            children: vec![],
        }
    }
}

/// Add up what the scan can free in each folder of the map. The findings'
/// paths must be real ones (see `real_path`).
pub fn annotate(node: &mut Node, findings: &[&Finding]) {
    let here = real_path(&node.path);
    let mine: Vec<&Finding> = findings
        .iter()
        .copied()
        .filter(|f| f.path.starts_with(&here))
        .collect();
    if matches!(node.kind, Kind::Files | Kind::Other) {
        // These stand for leftovers of the parent; findings belong to named folders.
        return;
    }
    node.cleanable = mine
        .iter()
        .map(|f| f.bytes_freed)
        .sum::<u64>()
        .min(node.bytes.max(1));
    for c in &mut node.children {
        annotate(c, &mine);
    }
}

/// Say what each mapped folder is, from Roomy's list of known folders.
pub fn label(node: &mut Node, catalog: &crate::known::Catalog) {
    if matches!(node.kind, Kind::Folder | Kind::Bundle | Kind::Personal) {
        node.known = catalog.lookup(&node.path);
    }
    for c in &mut node.children {
        label(c, catalog);
    }
}

/// `/var`, `/tmp` and `/etc` are links into `/private`; the map uses the real place.
pub fn real_path(path: &Path) -> PathBuf {
    if ["/var", "/tmp", "/etc"].iter().any(|p| path.starts_with(p)) {
        Path::new("/private").join(path.strip_prefix("/").unwrap_or(path))
    } else {
        path.to_path_buf()
    }
}

/// Map all roots, mark what the findings can free, and list the largest files.
pub fn build(
    roots: &[PathBuf],
    findings: &[Finding],
    opts: &MapOptions,
) -> (Vec<Node>, Vec<LargeFile>) {
    // The scan says /var/folders, the disk walk /private/var/folders: same place.
    let real: Vec<Finding> = findings
        .iter()
        .filter(|f| f.section() != crate::Section::Blocked)
        .cloned()
        .map(|mut f| {
            f.path = real_path(&f.path);
            f
        })
        .collect();
    let refs: Vec<&Finding> = real.iter().collect();
    let walked: Vec<(Node, Vec<(u64, PathBuf, u64)>)> = roots
        .par_iter()
        .filter_map(|r| map_root_with_files(r, opts))
        .collect();
    let mut nodes = Vec::new();
    let mut big = Vec::new();
    for (mut n, files) in walked {
        rebase(&mut n);
        annotate(&mut n, &refs);
        nodes.push(n);
        big.extend(files);
    }
    big.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
    big.dedup_by(|a, b| a.1 == b.1);
    big.truncate(opts.large_limit);
    let large = big
        .into_iter()
        .map(|(bytes, path, modified)| {
            let path = shown(&path);
            let real = real_path(&path);
            let cleanable = refs
                .iter()
                .filter(|f| real.starts_with(&f.path))
                .map(|f| f.bytes_freed)
                .max()
                .unwrap_or(0)
                .min(bytes);
            LargeFile {
                path,
                bytes,
                modified,
                cleanable,
                known: None,
            }
        })
        .collect();
    (nodes, large)
}

/// Say which known folder each large file sits in, however deep.
pub fn label_large(files: &mut [LargeFile], catalog: &crate::known::Catalog) {
    for f in files {
        f.known = f.path.parent().and_then(|p| catalog.lookup_within(p));
    }
}

/// A short text view for the terminal.
pub fn render(doc: &MapDocument, home: &Path, depth: usize) -> String {
    use crate::report::{human_bytes, tilde};
    let mut out = String::new();
    if let Some(used) = doc.used_bytes {
        let other = used.saturating_sub(doc.mapped_bytes);
        out.push_str(&format!(
            "Used {} · mapped {} · macOS, system data and snapshots ~{}\n",
            human_bytes(used),
            human_bytes(doc.mapped_bytes),
            human_bytes(other)
        ));
    }
    out.push_str(&format!(
        "Roomy can free {} of it.\n\n",
        human_bytes(doc.cleanable_bytes)
    ));
    fn walk(n: &Node, level: usize, depth: usize, home: &Path, out: &mut String) {
        let label = if level == 0 {
            tilde(&n.path, home)
        } else {
            n.name.clone()
        };
        let free = if n.cleanable > 0 {
            format!("   can free {}", human_bytes(n.cleanable))
        } else {
            String::new()
        };
        let note = match n.kind {
            Kind::Personal => "   your files",
            Kind::Unreadable => "   no access",
            _ => "",
        };
        out.push_str(&format!(
            "{:>9}  {}{label}{free}{note}\n",
            human_bytes(n.bytes),
            "  ".repeat(level)
        ));
        if level < depth {
            for c in n.children.iter().filter(|c| c.bytes >= 500_000_000) {
                walk(c, level + 1, depth, home, out);
            }
        }
    }
    for r in &doc.roots {
        walk(r, 0, depth, home, &mut out);
    }
    if !doc.large_files.is_empty() {
        out.push_str("\nLargest files\n");
        for f in doc.large_files.iter().take(15) {
            out.push_str(&format!(
                "{:>9}  {}\n",
                human_bytes(f.bytes),
                tilde(&f.path, home)
            ));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::rules::Risk;
    use crate::verify::Status;

    #[test]
    fn labels_known_folders() {
        let home = Path::new("/Users/me");
        let list = "[[folder]]\npath = \"~/.cache/uv\"\nname = \"uv cache\"\nowner = \"uv\"\nwhat = \"x.\"\nkind = \"cache\"\nregrows = \"yes\"\n";
        let cat = crate::known::Catalog::parse(&[list], home).unwrap();
        let uv = Node {
            path: "/Users/me/.cache/uv".into(),
            name: "uv".into(),
            kind: Kind::Folder,
            bytes: 1,
            cleanable: 0,
            known: None,
            children: vec![],
        };
        let files = Node {
            path: "/Users/me/.cache/uv".into(),
            name: "Files".into(),
            kind: Kind::Files,
            bytes: 1,
            cleanable: 0,
            known: None,
            children: vec![],
        };
        let mut root = Node {
            path: "/Users/me/.cache".into(),
            name: ".cache".into(),
            kind: Kind::Folder,
            bytes: 2,
            cleanable: 0,
            known: None,
            children: vec![uv, files],
        };
        label(&mut root, &cat);
        assert!(root.known.is_none());
        assert_eq!(root.children[0].known.as_ref().unwrap().name, "uv cache");
        assert!(
            root.children[1].known.is_none(),
            "loose files aren't the folder"
        );
    }

    #[test]
    fn data_volume_shows_as_root() {
        let leaf = Node {
            path: "/System/Volumes/Data/Users/me/x".into(),
            name: "x".into(),
            kind: Kind::Folder,
            bytes: 1,
            cleanable: 0,
            known: None,
            children: vec![],
        };
        let mut n = Node {
            path: DATA_VOLUME.into(),
            name: DATA_VOLUME.into(),
            kind: Kind::Folder,
            bytes: 1,
            cleanable: 0,
            known: None,
            children: vec![leaf],
        };
        rebase(&mut n);
        assert_eq!(n.path, PathBuf::from("/"));
        assert_eq!(n.name, "/");
        assert_eq!(n.children[0].path, PathBuf::from("/Users/me/x"));
    }

    #[test]
    fn personal_folders_found_through_the_data_volume() {
        let home = Path::new("/Users/me");
        assert_eq!(
            kind_of(
                Path::new("/System/Volumes/Data/Users/me/Documents"),
                "Documents",
                home
            ),
            Kind::Personal
        );
        assert_eq!(
            kind_of(Path::new("/Users/me/Documents"), "Documents", home),
            Kind::Personal
        );
    }

    #[test]
    fn whole_disk_roots() {
        assert_eq!(disk_roots(true), vec![PathBuf::from(DATA_VOLUME)]);
    }

    fn file(p: &Path, n: usize) {
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, vec![7u8; n]).unwrap();
    }

    fn opts(home: &Path) -> MapOptions {
        MapOptions {
            max_depth: 3,
            min_bytes: 50_000,
            max_children: 2,
            large_min_bytes: u64::MAX,
            large_limit: 0,
            home: home.to_path_buf(),
        }
    }

    fn large_opts(h: &Path) -> MapOptions {
        MapOptions {
            large_min_bytes: 100_000,
            large_limit: 2,
            ..opts(h)
        }
    }

    #[test]
    fn largest_files_are_listed_biggest_first() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        file(&h.join("a/one.bin"), 300_000);
        file(&h.join("a/b/c/d/e/deep.bin"), 200_000); // below max_depth: found by total()
        file(&h.join("small.bin"), 150_000);
        file(&h.join("tiny.bin"), 1_000);
        let (_, large) = build(&[h.to_path_buf()], &[], &large_opts(h));
        let names: Vec<_> = large
            .iter()
            .map(|f| f.path.file_name().unwrap().to_owned())
            .collect();
        assert_eq!(names, ["one.bin", "deep.bin"]);
        assert!(large[0].modified > 0);
    }

    #[test]
    fn largest_files_skip_the_trash() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        file(&h.join(".Trash/old.mov"), 300_000);
        file(&h.join("Movies/new.mov"), 200_000);
        let (_, large) = build(&[h.to_path_buf()], &[], &large_opts(h));
        assert_eq!(large.len(), 1, "{large:?}");
        assert!(large[0].path.ends_with("Movies/new.mov"));
    }

    #[test]
    fn large_files_say_which_known_folder_they_are_in() {
        let home = Path::new("/Users/me");
        let list = "[[folder]]\npath = \"~/Library/Developer/Xcode/DerivedData\"\nname = \"Xcode builds\"\nowner = \"Xcode\"\nwhat = \"x.\"\nkind = \"buildOutput\"\nregrows = \"yes\"\n";
        let cat = crate::known::Catalog::parse(&[list], home).unwrap();
        let mut files = vec![LargeFile {
            path: "/Users/me/Library/Developer/Xcode/DerivedData/App-x/Build/Products/big.a".into(),
            bytes: 1,
            modified: 0,
            cleanable: 0,
            known: None,
        }];
        label_large(&mut files, &cat);
        assert_eq!(
            files[0].known.as_ref().map(|k| k.name.as_str()),
            Some("Xcode builds")
        );
    }

    #[test]
    fn largest_files_skip_bundles_and_hard_links() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        file(&h.join("Tool.app/Contents/big"), 300_000);
        file(&h.join("x/orig.bin"), 200_000);
        fs::hard_link(h.join("x/orig.bin"), h.join("x/link.bin")).unwrap();
        let o = MapOptions {
            large_limit: 10,
            ..large_opts(h)
        };
        let (_, large) = build(&[h.to_path_buf()], &[], &o);
        assert_eq!(large.len(), 1, "{large:?}");
        assert!(!large[0].path.starts_with(h.join("Tool.app")));
    }

    fn find<'a>(n: &'a Node, name: &str) -> &'a Node {
        n.children
            .iter()
            .find(|c| c.name == name)
            .unwrap_or_else(|| {
                panic!(
                    "no {name} in {:?}",
                    n.children.iter().map(|c| &c.name).collect::<Vec<_>>()
                )
            })
    }

    fn finding(path: &Path, bytes: u64) -> Finding {
        Finding {
            rule: "r".into(),
            category: "c".into(),
            risk: Risk::Safe,
            status: Status::Ready,
            reason: None,
            path: path.to_path_buf(),
            bytes_on_disk: bytes,
            bytes_freed: bytes,
            files: 1,
            clean: None,
            explain: String::new(),
            detail: None,
            label: None,
        }
    }

    #[test]
    fn maps_sizes_groups_small_and_marks_cleanable() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        file(&h.join("code/big/target/a"), 400_000);
        file(&h.join("code/big/src/main.rs"), 100_000);
        file(&h.join("code/mid/x"), 200_000);
        file(&h.join("code/tiny1/x"), 1_000);
        file(&h.join("code/tiny2/x"), 1_000);
        file(&h.join("code/l1"), 20_000);
        file(&h.join("code/l2"), 20_000);
        file(&h.join("code/l3"), 20_000);
        file(&h.join("Tool.app/Contents/bin"), 300_000);
        file(&h.join("Documents/notes.txt"), 60_000);
        fs::hard_link(h.join("code/mid/x"), h.join("code/mid/x-link")).unwrap();

        let findings = vec![finding(&h.join("code/big/target"), 400_000)];
        let root = &build(&[h.to_path_buf()], &findings, &opts(h)).0[0];
        let code = find(root, "code");
        let big = find(code, "big");
        assert!(big.bytes >= 500_000 && big.bytes < 600_000, "{}", big.bytes);
        assert_eq!(big.cleanable, 400_000);
        assert_eq!(code.cleanable, 400_000);
        assert_eq!(root.cleanable, 400_000);
        let mid = find(code, "mid");
        assert!(mid.bytes < 300_000, "hard link counted once: {}", mid.bytes);
        assert_eq!(
            code.children
                .iter()
                .filter(|c| c.kind == Kind::Folder)
                .count(),
            2,
            "max_children"
        );
        let files = find(code, "Files here");
        assert_eq!(files.kind, Kind::Files);
        assert!(find(code, "Smaller items").bytes > 0);
        let sum: u64 = code.children.iter().map(|c| c.bytes).sum();
        assert_eq!(sum, code.bytes, "children add up to the parent");

        let app = find(root, "Tool.app");
        assert_eq!(app.kind, Kind::Bundle);
        assert!(app.children.is_empty() && app.bytes >= 300_000);
        assert_eq!(
            kind_of(&h.join("Documents"), "Documents", h),
            Kind::Personal
        );
        assert_eq!(
            kind_of(&h.join("x/Photos.photoslibrary"), "Photos.photoslibrary", h),
            Kind::Personal
        );
    }

    #[test]
    fn big_files_are_their_own_blocks() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        file(&h.join("Movies/film.mov"), 300_000);
        file(&h.join("Movies/a.txt"), 1_000);
        let root = &build(&[h.to_path_buf()], &[], &opts(h)).0[0];
        let movies = find(root, "Movies");
        let film = find(movies, "film.mov");
        assert_eq!(film.kind, Kind::File);
        assert_eq!(film.path, h.join("Movies/film.mov"));
        assert!(film.children.is_empty());
        let sum: u64 = movies.children.iter().map(|c| c.bytes).sum();
        assert_eq!(sum, movies.bytes, "children add up to the parent");
    }

    #[test]
    fn file_leaf_counts_a_finding_at_its_path() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        file(&h.join("Downloads/big.part"), 200_000);
        let f = finding(&h.join("Downloads/big.part"), 200_000);
        let root = &build(&[h.to_path_buf()], &[f], &opts(h)).0[0];
        assert_eq!(find(find(root, "Downloads"), "big.part").cleanable, 200_000);
    }

    #[test]
    fn deep_folders_are_counted_not_listed() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        file(&h.join("a/b/c/d/e/f/g"), 300_000);
        let root = map_root(h, &opts(h)).unwrap();
        let c = find(find(find(&root, "a"), "b"), "c");
        assert!(c.children.is_empty(), "depth 3 is the last listed level");
        assert!(c.bytes >= 300_000);
    }

    #[test]
    fn unreadable_folders_are_marked() {
        use std::os::unix::fs::PermissionsExt;
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        file(&h.join("locked/secret"), 100_000);
        fs::set_permissions(h.join("locked"), fs::Permissions::from_mode(0o000)).unwrap();
        let root = map_root(h, &opts(h)).unwrap();
        fs::set_permissions(h.join("locked"), fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(find(&root, "locked").kind, Kind::Unreadable);
    }

    #[test]
    fn a_finding_in_var_counts_in_private_var() {
        let at = "/private/var/folders/xx/yy/C/clang/ModuleCache";
        let mut node = Node {
            path: at.into(),
            name: "ModuleCache".into(),
            kind: Kind::Folder,
            bytes: 500,
            cleanable: 0,
            children: vec![],
            known: None,
        };
        let mut f = finding(Path::new("/var/folders/xx/yy/C/clang/ModuleCache"), 500);
        f.path = real_path(&f.path);
        annotate(&mut node, &[&f]);
        assert_eq!(node.cleanable, 500);
        assert_eq!(
            real_path(Path::new("/Users/me/var")),
            Path::new("/Users/me/var")
        );
    }
}
