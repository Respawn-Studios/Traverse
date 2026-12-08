use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::macos::fs::MetadataExt as MacMetadataExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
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
    fn b06_sha256_ctx_size() -> usize;
    fn b06_sha256_init(ctx: *mut std::ffi::c_void);
    fn b06_sha256_update(ctx: *mut std::ffi::c_void, data: *const std::ffi::c_void, size: usize);
    fn b06_sha256_final(ctx: *mut std::ffi::c_void, output: *mut u8);
}

const SF_DATALESS: u32 = 0x4000_0000;
const SF_FIRMLINK: u32 = 0x0080_0000;
const O_NOFOLLOW_DARWIN: i32 = 0x0100;
const PARTIAL_WINDOW: usize = 4096;
const STREAM_CHUNK: usize = 256 * 1024;
const MAX_DEPTH: usize = 128;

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

struct StreamingSha256 {
    /// 8-byte aligned stack storage (256 bytes >= sizeof(CC_SHA256_CTX) == 104 bytes on macOS).
    ctx: [u64; 32],
}

impl StreamingSha256 {
    fn new() -> Self {
        let size = unsafe { b06_sha256_ctx_size() };
        debug_assert!(size <= std::mem::size_of::<[u64; 32]>());
        let mut ctx = [0u64; 32];
        unsafe { b06_sha256_init(ctx.as_mut_ptr() as *mut std::ffi::c_void) };
        Self { ctx }
    }

    fn update(&mut self, bytes: &[u8]) {
        if bytes.is_empty() {
            return;
        }
        unsafe {
            b06_sha256_update(
                self.ctx.as_mut_ptr() as *mut std::ffi::c_void,
                bytes.as_ptr() as *const std::ffi::c_void,
                bytes.len(),
            );
        }
    }

    fn finalize(mut self) -> [u8; 32] {
        let mut out = [0u8; 32];
        unsafe {
            b06_sha256_final(self.ctx.as_mut_ptr() as *mut std::ffi::c_void, out.as_mut_ptr());
        }
        out
    }
}

#[derive(Clone)]
struct FileItem {
    path: PathBuf,
    size: u64,
}

fn read_exact_window(file: &mut File, buf: &mut [u8]) -> Option<usize> {
    let mut filled = 0usize;
    while filled < buf.len() {
        match file.read(&mut buf[filled..]) {
            Ok(0) => break,
            Ok(n) => filled += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
    }
    Some(filled)
}

fn open_regular_nofollow(path: &Path) -> Option<File> {
    OpenOptions::new()
        .read(true)
        .custom_flags(O_NOFOLLOW_DARWIN)
        .open(path)
        .ok()
}

fn partial_hash(path: &Path, size: u64) -> Option<[u8; 32]> {
    if unsafe { b06_cancelled() } != 0 {
        return None;
    }
    let mut file = open_regular_nofollow(path)?;
    let meta = file.metadata().ok()?;
    if !meta.is_file() || meta.len() != size || (meta.st_flags() & SF_DATALESS) != 0 {
        return None;
    }
    let mut hasher = StreamingSha256::new();
    let mut buf = [0u8; PARTIAL_WINDOW];
    let n1 = read_exact_window(&mut file, &mut buf)?;
    hasher.update(&buf[..n1]);

    if size > (PARTIAL_WINDOW as u64) * 3 {
        let mid = size / 2 - (PARTIAL_WINDOW as u64) / 2;
        file.seek(SeekFrom::Start(mid)).ok()?;
        let n2 = read_exact_window(&mut file, &mut buf)?;
        if n2 != PARTIAL_WINDOW {
            return None;
        }
        hasher.update(&buf[..n2]);
    }
    if size > PARTIAL_WINDOW as u64 {
        let tail = size.saturating_sub(PARTIAL_WINDOW as u64);
        file.seek(SeekFrom::Start(tail)).ok()?;
        let n3 = read_exact_window(&mut file, &mut buf)?;
        if n3 == 0 {
            return None;
        }
        hasher.update(&buf[..n3]);
    }
    Some(hasher.finalize())
}

fn full_hash(path: &Path, expected_size: u64, buf: &mut [u8]) -> Option<[u8; 32]> {
    if unsafe { b06_cancelled() } != 0 {
        return None;
    }
    let mut file = open_regular_nofollow(path)?;
    let meta = file.metadata().ok()?;
    if !meta.is_file() || meta.len() != expected_size || (meta.st_flags() & SF_DATALESS) != 0 {
        return None;
    }
    let mut hasher = StreamingSha256::new();
    let mut total_read: u64 = 0;
    loop {
        if unsafe { b06_cancelled() } != 0 {
            return None;
        }
        match file.read(buf) {
            Ok(0) => break,
            Ok(n) => {
                total_read = total_read.saturating_add(n as u64);
                if total_read > expected_size {
                    return None;
                }
                hasher.update(&buf[..n]);
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
    }
    if total_read != expected_size {
        return None;
    }
    Some(hasher.finalize())
}

fn hex_string(bytes: &[u8; 32]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(64);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn is_excluded_path(path: &Path, is_dir: bool) -> bool {
    let bytes = path.as_os_str().as_encoded_bytes();
    if policy::excludes_for(bytes, is_dir, policy::Profile::Standard) {
        return true;
    }
    // Also check standard home-relative sensitive directories even when scanning a subpath
    if let Some(name) = path.file_name().and_then(|n| n.to_str()) {
        if is_dir && matches!(name, ".Trash" | ".ssh" | ".gnupg" | ".aws" | "Keychains" | "CloudStorage" | "Mobile Documents") {
            return true;
        }
        if is_dir && name.ends_with(".photoslibrary") {
            return true;
        }
    }
    false
}

/// Multi-threaded 3-stage duplicate finder:
///   1. Parallel directory walk with privacy/device/firmlink/dataless/cycle guards -> group by exact size
///   2. Parallel 12 KiB partial SHA-256 (head + mid + tail) -> prune non-matching sizes
///   3. Parallel streaming 256 KiB full SHA-256 -> emit verified duplicate groups as JSON
pub fn run(args: &[String]) -> Result<(), &'static str> {
    let start = Instant::now();
    let _main_policy = ThreadPolicyGuard::establish();

    let mut root: Option<PathBuf> = None;
    let mut min_bytes: u64 = 1;
    let mut max_groups: usize = 200;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--min-bytes" if i + 1 < args.len() => {
                min_bytes = args[i + 1].parse::<u64>().unwrap_or(1).max(1);
                i += 2;
            }
            "--max-groups" if i + 1 < args.len() => {
                max_groups = args[i + 1].parse::<usize>().unwrap_or(200).clamp(1, 5000);
                i += 2;
            }
            p if !p.starts_with("--") && root.is_none() => {
                root = Some(PathBuf::from(p));
                i += 1;
            }
            _ => {
                i += 1;
            }
        }
    }

    let root_path = root.ok_or("missing_root")?;
    let root_meta = fs::symlink_metadata(&root_path).map_err(|_| "invalid_root")?;
    if !root_meta.is_dir() || root_meta.file_type().is_symlink() || (root_meta.st_flags() & SF_DATALESS) != 0 {
        return Err("invalid_root");
    }
    let root_dev = root_meta.dev();

    let threads = std::thread::available_parallelism()
        .map(|n| n.get().clamp(2, 8))
        .unwrap_or(4);

    // Stage 1: Parallel directory walk collecting files >= min_bytes on the same device
    let queue: Mutex<VecDeque<(PathBuf, usize)>> = Mutex::new(VecDeque::from([(root_path.clone(), 0usize)]));
    let active_workers = Mutex::new(0usize);
    let seen_dirs: Mutex<HashSet<(u64, u64)>> = Mutex::new(HashSet::from([(root_meta.dev(), root_meta.ino())]));
    let by_size: Mutex<HashMap<u64, Vec<FileItem>>> = Mutex::new(HashMap::new());
    let seen_inodes: Mutex<HashSet<(u64, u64)>> = Mutex::new(HashSet::new());
    let scanned_files = Mutex::new(0u64);

    std::thread::scope(|scope| {
        for _ in 0..threads {
            scope.spawn(|| {
                let _guard = ThreadPolicyGuard::establish();
                let mut local_files: Vec<(u64, u64, u64, PathBuf)> = Vec::with_capacity(256);
                loop {
                    if unsafe { b06_cancelled() } != 0 {
                        break;
                    }
                    let next = {
                        let mut q = queue.lock().unwrap_or_else(|e| e.into_inner());
                        if let Some(dir) = q.pop_front() {
                            *active_workers.lock().unwrap_or_else(|e| e.into_inner()) += 1;
                            Some(dir)
                        } else if *active_workers.lock().unwrap_or_else(|e| e.into_inner()) == 0 {
                            break;
                        } else {
                            None
                        }
                    };
                    let Some((dir, depth)) = next else {
                        std::thread::sleep(std::time::Duration::from_millis(1));
                        continue;
                    };

                    if let Ok(read_dir) = fs::read_dir(&dir) {
                        let mut subdirs: Vec<(PathBuf, usize)> = Vec::new();
                        for entry in read_dir.flatten() {
                            if unsafe { b06_cancelled() } != 0 {
                                break;
                            }
                            let path = entry.path();
                            let Ok(meta) = fs::symlink_metadata(&path) else { continue };
                            if meta.file_type().is_symlink() {
                                continue;
                            }
                            if meta.dev() != root_dev {
                                continue;
                            }
                            let flags = meta.st_flags();
                            if (flags & (SF_DATALESS | SF_FIRMLINK)) != 0 {
                                continue;
                            }
                            if meta.is_dir() {
                                if depth >= MAX_DEPTH || is_excluded_path(&path, true) {
                                    continue;
                                }
                                let dir_key = (meta.dev(), meta.ino());
                                if seen_dirs.lock().unwrap_or_else(|e| e.into_inner()).insert(dir_key) {
                                    subdirs.push((path, depth + 1));
                                }
                            } else if meta.is_file() {
                                // Skip hardlinked files (trashing 1 link frees 0 bytes) & excluded files
                                if meta.nlink() > 1 || is_excluded_path(&path, false) {
                                    continue;
                                }
                                let size = meta.len();
                                if size >= min_bytes {
                                    local_files.push((meta.dev(), meta.ino(), size, path));
                                }
                            }
                        }
                        if !subdirs.is_empty() {
                            let mut q = queue.lock().unwrap_or_else(|e| e.into_inner());
                            for s in subdirs {
                                q.push_back(s);
                            }
                        }
                    }
                    *active_workers.lock().unwrap_or_else(|e| e.into_inner()) -= 1;
                }

                let mut global_map = by_size.lock().unwrap_or_else(|e| e.into_inner());
                let mut inodes = seen_inodes.lock().unwrap_or_else(|e| e.into_inner());
                let mut count = scanned_files.lock().unwrap_or_else(|e| e.into_inner());
                for (dev, ino, size, path) in local_files {
                    if inodes.insert((dev, ino)) {
                        *count += 1;
                        global_map.entry(size).or_default().push(FileItem { path, size });
                    }
                }
            });
        }
    });

    if unsafe { b06_cancelled() } != 0 {
        return Err("cancelled");
    }

    // Collect size-collision candidates (2+ files sharing exact size)
    let size_candidates: Vec<FileItem> = by_size
        .into_inner()
        .unwrap_or_else(|e| e.into_inner())
        .into_values()
        .filter(|v| v.len() >= 2)
        .flatten()
        .collect();

    // Stage 2: Parallel 12 KiB partial SHA-256 (per-thread local aggregation)
    let partial_work = Mutex::new(size_candidates);
    let partial_groups: Mutex<HashMap<(u64, [u8; 32]), Vec<FileItem>>> = Mutex::new(HashMap::new());

    std::thread::scope(|scope| {
        for _ in 0..threads {
            scope.spawn(|| {
                let _guard = ThreadPolicyGuard::establish();
                let mut local: HashMap<(u64, [u8; 32]), Vec<FileItem>> = HashMap::new();
                loop {
                    if unsafe { b06_cancelled() } != 0 {
                        break;
                    }
                    let item = { partial_work.lock().unwrap_or_else(|e| e.into_inner()).pop() };
                    let Some(item) = item else { break };
                    if let Some(h) = partial_hash(&item.path, item.size) {
                        local.entry((item.size, h)).or_default().push(item);
                    }
                }
                let mut global = partial_groups.lock().unwrap_or_else(|e| e.into_inner());
                for (k, v) in local {
                    global.entry(k).or_default().extend(v);
                }
            });
        }
    });

    if unsafe { b06_cancelled() } != 0 {
        return Err("cancelled");
    }

    // Stage 3: Parallel streaming 256 KiB full SHA-256 on partial-hash collisions.
    // Files <= PARTIAL_WINDOW (4096B) were already completely hashed in Stage 2!
    let mut small_verified: HashMap<(u64, [u8; 32]), Vec<PathBuf>> = HashMap::new();
    let mut full_candidates: Vec<FileItem> = Vec::new();
    for ((size, hash), items) in partial_groups.into_inner().unwrap_or_else(|e| e.into_inner()) {
        if items.len() < 2 {
            continue;
        }
        if size <= PARTIAL_WINDOW as u64 {
            small_verified.insert((size, hash), items.into_iter().map(|it| it.path).collect());
        } else {
            full_candidates.extend(items);
        }
    }

    let full_work = Mutex::new(full_candidates);
    let full_groups: Mutex<HashMap<(u64, [u8; 32]), Vec<PathBuf>>> = Mutex::new(small_verified);

    std::thread::scope(|scope| {
        for _ in 0..threads {
            scope.spawn(|| {
                let _guard = ThreadPolicyGuard::establish();
                let mut buf = vec![0u8; STREAM_CHUNK];
                let mut local: HashMap<(u64, [u8; 32]), Vec<PathBuf>> = HashMap::new();
                loop {
                    if unsafe { b06_cancelled() } != 0 {
                        break;
                    }
                    let item = { full_work.lock().unwrap_or_else(|e| e.into_inner()).pop() };
                    let Some(item) = item else { break };
                    if let Some(h) = full_hash(&item.path, item.size, &mut buf) {
                        local.entry((item.size, h)).or_default().push(item.path);
                    }
                }
                let mut global = full_groups.lock().unwrap_or_else(|e| e.into_inner());
                for (k, v) in local {
                    global.entry(k).or_default().extend(v);
                }
            });
        }
    });

    if unsafe { b06_cancelled() } != 0 {
        return Err("cancelled");
    }

    let mut groups: Vec<(u64, [u8; 32], Vec<String>)> = full_groups
        .into_inner()
        .unwrap_or_else(|e| e.into_inner())
        .into_iter()
        .filter(|(_, paths)| paths.len() >= 2)
        .map(|((size, hash), mut paths)| {
            paths.sort();
            let strings = paths
                .into_iter()
                .filter_map(|p| p.to_str().map(|s| s.to_owned()))
                .collect::<Vec<_>>();
            (size, hash, strings)
        })
        .filter(|(_, _, paths)| paths.len() >= 2)
        .collect();

    // Sort by largest reclaimable space first
    groups.sort_by(|a, b| {
        let ra = a.0.saturating_mul((a.2.len() - 1) as u64);
        let rb = b.0.saturating_mul((b.2.len() - 1) as u64);
        rb.cmp(&ra)
    });

    // Compute total reclaimable BEFORE truncating to max_groups
    let total_reclaimable: u64 = groups
        .iter()
        .map(|(size, _, paths)| size.saturating_mul((paths.len() - 1) as u64))
        .sum();
    let total_groups = groups.len();
    groups.truncate(max_groups);

    let elapsed_ms = start.elapsed().as_millis();
    let total_scanned = *scanned_files.lock().unwrap_or_else(|e| e.into_inner());

    let mut json = String::with_capacity(4096);
    json.push_str("{\"kind\":\"duplicates\",\"schema\":1,\"scanned_files\":");
    json.push_str(&total_scanned.to_string());
    json.push_str(",\"elapsed_ms\":");
    json.push_str(&elapsed_ms.to_string());
    json.push_str(",\"total_groups\":");
    json.push_str(&total_groups.to_string());
    json.push_str(",\"total_reclaimable\":");
    json.push_str(&total_reclaimable.to_string());
    json.push_str(",\"groups\":[");
    for (idx, (size, hash, paths)) in groups.iter().enumerate() {
        if idx > 0 {
            json.push(',');
        }
        let group_reclaimable = size.saturating_mul((paths.len() - 1) as u64);
        json.push_str("{\"size\":");
        json.push_str(&size.to_string());
        json.push_str(",\"reclaimable\":");
        json.push_str(&group_reclaimable.to_string());
        json.push_str(",\"sha256\":");
        json.push_str(&json_escape(&hex_string(hash)));
        json.push_str(",\"paths\":[");
        for (p_idx, p) in paths.iter().enumerate() {
            if p_idx > 0 {
                json.push(',');
            }
            json.push_str(&json_escape(p));
        }
        json.push_str("]}");
    }
    json.push_str("]}\n");

    let mut stdout = std::io::stdout().lock();
    stdout.write_all(json.as_bytes()).map_err(|_| "stdout_write")?;
    stdout.flush().map_err(|_| "stdout_flush")?;
    Ok(())
}
