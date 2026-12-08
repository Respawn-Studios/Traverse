use std::collections::HashSet;
use std::fs;
use std::io::Write;
use std::os::macos::fs::MetadataExt as MacMetadataExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Instant;

use crate::policy;

unsafe extern "C" {
    fn b06_cancelled() -> i32;
    fn b06_policy_get() -> i32;
    fn b06_policy_off() -> i32;
    fn b06_policy_restore(prev: i32) -> i32;
    fn b06_set_utility_qos() -> i32;
}

const SF_DATALESS: u32 = 0x4000_0000;
const SF_FIRMLINK: u32 = 0x0080_0000;
const HARD_MAX_DEPTH: usize = 128;

struct ThreadPolicyGuard {
    prev: i32,
}

impl ThreadPolicyGuard {
    fn establish() -> Self {
        let prev = unsafe { b06_policy_get() };
        unsafe {
            let _ = b06_set_utility_qos();
            let _ = b06_policy_off();
        }
        Self { prev }
    }
}

impl Drop for ThreadPolicyGuard {
    fn drop(&mut self) {
        if self.prev >= 0 {
            unsafe {
                let _ = b06_policy_restore(self.prev);
            }
        }
    }
}

struct TreeNode {
    name: String,
    path: String,
    size_bytes: u64,
    is_dir: bool,
    file_count: u64,
    dir_count: u64,
    children: Vec<TreeNode>,
}

struct SharedState {
    root_dev: u64,
    emit_depth: usize,
    max_children: usize,
    seen_dirs: Mutex<HashSet<(u64, u64)>>,
    seen_hardlinks: Mutex<HashSet<(u64, u64)>>,
}

fn is_cancelled() -> bool {
    unsafe { b06_cancelled() != 0 }
}

fn scan_subtree(
    dir_path: &Path,
    rel_prefix: &str,
    depth: usize,
    shared: &SharedState,
) -> Option<TreeNode> {
    if is_cancelled() || depth > HARD_MAX_DEPTH {
        return None;
    }
    let dir_name = dir_path
        .file_name()
        .map(|s| s.to_string_lossy().into_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| dir_path.to_string_lossy().into_owned());

    let mut total_bytes: u64 = 0;
    let mut file_count: u64 = 0;
    let mut dir_count: u64 = 1;
    let mut children: Vec<TreeNode> = Vec::new();
    let keep_children = depth < shared.emit_depth;

    let read_dir = match fs::read_dir(dir_path) {
        Ok(rd) => rd,
        Err(_) => {
            return Some(TreeNode {
                name: dir_name,
                path: dir_path.to_string_lossy().into_owned(),
                size_bytes: 0,
                is_dir: true,
                file_count: 0,
                dir_count: 1,
                children: Vec::new(),
            });
        }
    };

    for entry in read_dir.flatten() {
        if is_cancelled() {
            return None;
        }
        let child_path = entry.path();
        let meta = match fs::symlink_metadata(&child_path) {
            Ok(m) => m,
            Err(_) => continue,
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        if meta.dev() != shared.root_dev {
            continue;
        }
        let flags = meta.st_flags();
        if (flags & (SF_DATALESS | SF_FIRMLINK)) != 0 {
            continue;
        }
        let name = entry.file_name().to_string_lossy().into_owned();
        let rel = if rel_prefix.is_empty() {
            name.clone()
        } else {
            format!("{rel_prefix}/{name}")
        };
        let is_dir = meta.is_dir();
        if policy::excludes_for(child_path.as_os_str().as_encoded_bytes(), is_dir, policy::Profile::Standard) {
            continue;
        }

        if is_dir {
            let key = (meta.dev(), meta.ino());
            let inserted = match shared.seen_dirs.lock() {
                Ok(mut guard) => guard.insert(key),
                Err(_) => false,
            };
            if !inserted {
                continue;
            }
            if let Some(sub) = scan_subtree(&child_path, &rel, depth + 1, shared) {
                total_bytes = total_bytes.saturating_add(sub.size_bytes);
                file_count = file_count.saturating_add(sub.file_count);
                dir_count = dir_count.saturating_add(sub.dir_count);
                if keep_children && sub.size_bytes > 0 {
                    children.push(sub);
                }
            }
        } else if meta.is_file() {
            if meta.nlink() > 1 {
                let key = (meta.dev(), meta.ino());
                let first_seen = match shared.seen_hardlinks.lock() {
                    Ok(mut guard) => guard.insert(key),
                    Err(_) => true,
                };
                if !first_seen {
                    continue;
                }
            }
            // Prefer physical blocks*512 when available and non-zero, else logical size.
            let physical = meta.blocks().saturating_mul(512);
            let logical = meta.len();
            let size = if physical > 0 && physical <= logical.saturating_mul(4) {
                physical
            } else {
                logical
            };
            total_bytes = total_bytes.saturating_add(size);
            file_count = file_count.saturating_add(1);
            if keep_children && size > 0 {
                children.push(TreeNode {
                    name,
                    path: child_path.to_string_lossy().into_owned(),
                    size_bytes: size,
                    is_dir: false,
                    file_count: 1,
                    dir_count: 0,
                    children: Vec::new(),
                });
            }
        }
    }

    if keep_children && !children.is_empty() {
        children.sort_by(|a, b| b.size_bytes.cmp(&a.size_bytes));
        if children.len() > shared.max_children {
            children.truncate(shared.max_children);
        }
    }

    Some(TreeNode {
        name: dir_name,
        path: dir_path.to_string_lossy().into_owned(),
        size_bytes: total_bytes,
        is_dir: true,
        file_count,
        dir_count,
        children,
    })
}

fn escape_json(s: &str, out: &mut String) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                use std::fmt::Write as _;
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

fn write_node_json(node: &TreeNode, out: &mut String) {
    use std::fmt::Write as _;
    out.push_str("{\"name\":");
    escape_json(&node.name, out);
    out.push_str(",\"path\":");
    escape_json(&node.path, out);
    let _ = write!(
        out,
        ",\"size_bytes\":{},\"is_dir\":{},\"file_count\":{},\"children\":[",
        node.size_bytes,
        if node.is_dir { "true" } else { "false" },
        node.file_count
    );
    for (idx, child) in node.children.iter().enumerate() {
        if idx > 0 {
            out.push(',');
        }
        write_node_json(child, out);
    }
    out.push_str("]}");
}

pub fn run(args: &[String]) -> std::result::Result<(), &'static str> {
    let _policy_guard = ThreadPolicyGuard::establish();
    let started = Instant::now();

    if args.len() < 2 {
        return Err("missing_root");
    }
    let root = PathBuf::from(&args[1]);
    let mut emit_depth: usize = 3;
    let mut max_children: usize = 32;

    let mut i = 2;
    while i < args.len() {
        if args[i] == "--max-depth" && i + 1 < args.len() {
            if let Ok(v) = args[i + 1].parse::<usize>() {
                emit_depth = v.clamp(1, 6);
            }
            i += 2;
        } else if args[i] == "--max-children" && i + 1 < args.len() {
            if let Ok(v) = args[i + 1].parse::<usize>() {
                max_children = v.clamp(4, 128);
            }
            i += 2;
        } else {
            i += 1;
        }
    }

    let root_meta = fs::symlink_metadata(&root).map_err(|_| "invalid_root")?;
    if !root_meta.is_dir() || root_meta.file_type().is_symlink() || (root_meta.st_flags() & SF_DATALESS) != 0 {
        return Err("root_not_directory");
    }
    let root_dev = root_meta.dev();

    let mut initial_seen = HashSet::new();
    initial_seen.insert((root_dev, root_meta.ino()));
    let shared = SharedState {
        root_dev,
        emit_depth,
        max_children,
        seen_dirs: Mutex::new(initial_seen),
        seen_hardlinks: Mutex::new(HashSet::new()),
    };

    // Collect top-level entries first so subdirectories can be scanned in parallel via std::thread::scope.
    let mut top_dirs: Vec<(PathBuf, String)> = Vec::new();
    let mut top_children: Vec<TreeNode> = Vec::new();
    let mut total_bytes: u64 = 0;
    let mut total_files: u64 = 0;
    let mut total_dirs: u64 = 1;

    if let Ok(rd) = fs::read_dir(&root) {
        for entry in rd.flatten() {
            if is_cancelled() {
                return Err("cancelled");
            }
            let path = entry.path();
            let meta = match fs::symlink_metadata(&path) {
                Ok(m) => m,
                Err(_) => continue,
            };
            if meta.file_type().is_symlink() || meta.dev() != root_dev {
                continue;
            }
            let flags = meta.st_flags();
            if (flags & (SF_DATALESS | SF_FIRMLINK)) != 0 {
                continue;
            }
            let name = entry.file_name().to_string_lossy().into_owned();
            let is_dir = meta.is_dir();
            if policy::excludes_for(path.as_os_str().as_encoded_bytes(), is_dir, policy::Profile::Standard) {
                continue;
            }
            if is_dir {
                let inserted = match shared.seen_dirs.lock() {
                    Ok(mut g) => g.insert((meta.dev(), meta.ino())),
                    Err(_) => false,
                };
                if inserted {
                    top_dirs.push((path, name));
                }
            } else if meta.is_file() {
                if meta.nlink() > 1 {
                    let first = match shared.seen_hardlinks.lock() {
                        Ok(mut g) => g.insert((meta.dev(), meta.ino())),
                        Err(_) => true,
                    };
                    if !first {
                        continue;
                    }
                }
                let physical = meta.blocks().saturating_mul(512);
                let logical = meta.len();
                let size = if physical > 0 && physical <= logical.saturating_mul(4) {
                    physical
                } else {
                    logical
                };
                total_bytes = total_bytes.saturating_add(size);
                total_files = total_files.saturating_add(1);
                if size > 0 {
                    top_children.push(TreeNode {
                        name,
                        path: path.to_string_lossy().into_owned(),
                        size_bytes: size,
                        is_dir: false,
                        file_count: 1,
                        dir_count: 0,
                        children: Vec::new(),
                    });
                }
            }
        }
    }

    let worker_count = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .clamp(1, 8)
        .min(top_dirs.len().max(1));

    let queue = Mutex::new(top_dirs);
    let results: Mutex<Vec<TreeNode>> = Mutex::new(Vec::new());

    std::thread::scope(|s| {
        for _ in 0..worker_count {
            let queue_ref = &queue;
            let results_ref = &results;
            let shared_ref = &shared;
            s.spawn(move || {
                let _guard = ThreadPolicyGuard::establish();
                let mut local = Vec::new();
                loop {
                    if is_cancelled() {
                        break;
                    }
                    let next = match queue_ref.lock() {
                        Ok(mut q) => q.pop(),
                        Err(_) => None,
                    };
                    let Some((dir_path, rel_name)) = next else {
                        break;
                    };
                    if let Some(node) = scan_subtree(&dir_path, &rel_name, 1, shared_ref) {
                        local.push(node);
                    }
                }
                if let Ok(mut out) = results_ref.lock() {
                    out.extend(local);
                }
            });
        }
    });

    if is_cancelled() {
        return Err("cancelled");
    }

    if let Ok(mut scanned_dirs) = results.into_inner() {
        for node in scanned_dirs.drain(..) {
            total_bytes = total_bytes.saturating_add(node.size_bytes);
            total_files = total_files.saturating_add(node.file_count);
            total_dirs = total_dirs.saturating_add(node.dir_count);
            if node.size_bytes > 0 {
                top_children.push(node);
            }
        }
    }

    top_children.sort_by(|a, b| b.size_bytes.cmp(&a.size_bytes));
    if top_children.len() > max_children {
        top_children.truncate(max_children);
    }

    let root_name = root
        .file_name()
        .map(|s| s.to_string_lossy().into_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| root.to_string_lossy().into_owned());

    let root_node = TreeNode {
        name: root_name,
        path: root.to_string_lossy().into_owned(),
        size_bytes: total_bytes,
        is_dir: true,
        file_count: total_files,
        dir_count: total_dirs,
        children: top_children,
    };

    let elapsed_ms = started.elapsed().as_millis() as u64;
    let mut json = String::with_capacity(16 * 1024);
    use std::fmt::Write as _;
    json.push_str("{\"kind\":\"space_tree\",\"schema\":1,\"root\":");
    escape_json(&root.to_string_lossy(), &mut json);
    let _ = write!(
        json,
        ",\"elapsed_ms\":{},\"total_bytes\":{},\"total_files\":{},\"total_dirs\":{},\"tree\":",
        elapsed_ms, total_bytes, total_files, total_dirs
    );
    write_node_json(&root_node, &mut json);
    json.push_str("}\n");

    let stdout = std::io::stdout();
    let mut handle = stdout.lock();
    handle.write_all(json.as_bytes()).map_err(|_| "stdout_write")?;
    handle.flush().map_err(|_| "stdout_flush")?;
    Ok(())
}
