// Aggregate file types and extensions from the sealed catalog. The app never
// accumulates the hierarchy, and bytes are counted per recorded name.
const EXTENSION_DISTINCT_LIMIT: usize = 4096;
const EXTENSION_BREAKDOWN_LIMIT: usize = 16;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct FileBreakdownTotals {
    names: u64,
    unknown: u64,
    bytes: u64,
}

impl FileBreakdownTotals {
    fn observe(&mut self, amount: Option<u64>) -> Result<()> {
        self.merge(Self { names: 1, unknown: u64::from(amount.is_none()), bytes: amount.unwrap_or(0) })
    }

    fn merge(&mut self, other: Self) -> Result<()> {
        self.names = self.names.checked_add(other.names).ok_or("store_overflow")?;
        self.unknown = self.unknown.checked_add(other.unknown).ok_or("store_overflow")?;
        self.bytes = self.bytes.checked_add(other.bytes).ok_or("store_overflow")?;
        Ok(())
    }

    fn encode(self) -> String {
        json_map(vec![("names", quote(&self.names.to_string())), ("unknown", quote(&self.unknown.to_string())),
            ("bytes", quote(&self.bytes.to_string()))])
    }
}

fn stored_file_extension(name: &[u8]) -> Option<String> {
    let dot = name.iter().rposition(|byte| *byte == b'.').filter(|position| *position > 0)?;
    let suffix = &name[dot + 1..];
    if !(1..=16).contains(&suffix.len()) || !suffix.iter().all(|byte| byte.is_ascii_alphanumeric() || matches!(*byte, b'-' | b'_')) {
        return None;
    }
    Some(suffix.iter().map(|byte| char::from(byte.to_ascii_lowercase())).collect())
}

#[derive(Debug)]
struct ExtensionBreakdown {
    ranked: Vec<(String, FileBreakdownTotals)>,
    without_extension: FileBreakdownTotals,
    remainder: FileBreakdownTotals,
    total: FileBreakdownTotals,
}

fn rank_extensions(owner: Rc<Connection>, metric: u8, folder: u64, direct_only: bool) -> Result<Option<ExtensionBreakdown>> {
    let mode = match metric { 0 => 2, 3 => 4, _ => return Err("store_metric") };
    let mut breakdown = ExtensionBreakdown { ranked: Vec::new(), without_extension: FileBreakdownTotals::default(),
        remainder: FileBreakdownTotals::default(), total: FileBreakdownTotals::default() };
    let mut types: std::collections::BTreeMap<String, FileBreakdownTotals> = std::collections::BTreeMap::new();
    let visit = visit_stored_regular_files(owner, folder, direct_only, |cursor| {
        let row = PageRow::read(cursor, 0, mode)?;
        if row.kind != 0 { return Err("store_row"); }
        let amount = row.key.amount;
        if let Some(suffix) = stored_file_extension(&row.key.name) {
            if types.len() == EXTENSION_DISTINCT_LIMIT && !types.contains_key(&suffix) { return Err("extension_limit"); }
            types.entry(suffix).or_default().observe(amount)?;
        } else {
            breakdown.without_extension.observe(amount)?;
        }
        breakdown.total.observe(amount)
    });
    if let Err("extension_limit") = visit { return Ok(None); }
    visit?;
    for (suffix, totals) in types {
        if totals.names == totals.unknown { breakdown.remainder.merge(totals)?; }
        else { breakdown.ranked.push((suffix, totals)); }
    }
    breakdown.ranked.sort_unstable_by(|(left, a), (right, b)| b.bytes.cmp(&a.bytes).then_with(|| left.cmp(right)));
    for (_, totals) in breakdown.ranked.drain(EXTENSION_BREAKDOWN_LIMIT.min(breakdown.ranked.len())..) {
        breakdown.remainder.merge(totals)?;
    }
    Ok(Some(breakdown))
}

fn extension_breakdown(owner: Rc<Connection>, metric: u8, folder: u64, direct_only: bool) -> Result<()> {
    let breakdown = rank_extensions(owner, metric, folder, direct_only)?;
    if unsafe { super::b06_cancelled() } != 0 { return Err("cancelled"); }
    let mut frame = vec![("kind", quote("extension-breakdown")), ("revision", "1".into()),
        ("metric", metric.to_string()), ("folder", quote(&folder.to_string())),
        ("distinct_limit_reached", breakdown.is_none().to_string())];
    if direct_only { frame.push(("direct_files", "true".into())); }
    if let Some(breakdown) = breakdown {
        let rows = breakdown.ranked.into_iter().map(|(suffix, totals)|
            json_map(vec![("suffix", quote(&suffix)), ("totals", totals.encode())])).collect::<Vec<_>>().join(",");
        frame.extend([("rows", format!("[{rows}]")), ("without_extension", breakdown.without_extension.encode()),
            ("remainder", breakdown.remainder.encode()), ("total", breakdown.total.encode())]);
    }
    send(json_map(frame))
}

fn rank_size_bands(owner: Rc<Connection>, metric: u8, folder: u64, direct_only: bool,
                   criteria: LargestFileCriteria<'_>)
    -> Result<([FileBreakdownTotals; FileSizeBand::ALL.len()], FileBreakdownTotals, FileBreakdownTotals)> {
    let mode = match metric { 0 => 2, 3 => 4, _ => return Err("store_metric") };
    let mut groups = [FileBreakdownTotals::default(); FileSizeBand::ALL.len()];
    let mut unmeasured = FileBreakdownTotals::default();
    let mut total = FileBreakdownTotals::default();
    visit_stored_regular_files(owner, folder, direct_only, |cursor| {
        let row = PageRow::read(cursor, 0, mode)?;
        if row.kind != 0 { return Err("store_row"); }
        if !criteria.matches_name(&row.key.name) { return Ok(()); }
        if let Some(amount) = row.key.amount {
            if !criteria.matches_size(amount) { return Ok(()); }
            groups[FileSizeBand::of(amount) as usize].observe(Some(amount))?;
        } else {
            unmeasured.observe(None)?;
        }
        total.observe(row.key.amount)
    })?;
    Ok((groups, unmeasured, total))
}

fn size_breakdown(owner: Rc<Connection>, metric: u8, folder: u64, direct_only: bool,
                  criteria: LargestFileCriteria<'_>) -> Result<()> {
    let (groups, unmeasured, total) = rank_size_bands(owner, metric, folder, direct_only, criteria)?;
    if unsafe { super::b06_cancelled() } != 0 { return Err("cancelled"); }
    let rows = FileSizeBand::ALL.into_iter().zip(groups).filter(|(_, totals)| totals.names != 0)
        .map(|(band, totals)| json_map(vec![("band", (band as u8).to_string()), ("totals", totals.encode())]))
        .collect::<Vec<_>>().join(",");
    let mut frame = vec![("kind", quote("size-breakdown")), ("revision", "1".into()),
        ("metric", metric.to_string()), ("folder", quote(&folder.to_string())), ("rows", format!("[{rows}]")),
        ("unmeasured", unmeasured.encode()), ("total", total.encode())];
    if direct_only { frame.push(("direct_files", "true".into())); }
    append_largest_filter_facts(&mut frame, criteria);
    send(json_map(frame))
}

type RankedFileTypes = Vec<(usize, FileBreakdownTotals)>;

fn rank_folder_file_types(owner: Rc<Connection>, metric: u8, folder: u64, direct_only: bool) -> Result<(RankedFileTypes, FileBreakdownTotals)> {
    let mode = match metric { 0 => 2, 3 => 4, _ => return Err("store_metric") };
    let mut total = FileBreakdownTotals::default();
    let mut types = [FileBreakdownTotals::default(); FILE_TYPE_COUNT];
    visit_stored_regular_files(owner, folder, direct_only, |cursor| {
        let row = PageRow::read(cursor, 0, mode)?;
        if row.kind != 0 { return Err("store_row"); }
        let entry = types.get_mut(file_type(&row.key.name)).ok_or("store_type")?;
        entry.observe(row.key.amount)?;
        total.observe(row.key.amount)
    })?;
    let mut ranked: RankedFileTypes = types.into_iter().enumerate().filter(|(_, totals)| totals.names > 0).collect();
    ranked.sort_unstable_by(|(left, a), (right, b)| b.bytes.cmp(&a.bytes).then_with(|| left.cmp(right)));
    Ok((ranked, total))
}

fn folder_file_types(owner: Rc<Connection>, metric: u8, folder: u64, direct_only: bool) -> Result<()> {
    let (ranked, total) = rank_folder_file_types(owner, metric, folder, direct_only)?;
    if unsafe { super::b06_cancelled() } != 0 { return Err("cancelled"); }
    let rows = ranked.into_iter().map(|(file_type, totals)| {
        json_map(vec![("type", file_type.to_string()), ("totals", totals.encode())])
    }).collect::<Vec<_>>().join(",");
    let mut frame = vec![("kind", quote("folder-file-types")), ("revision", "1".into()),
        ("classification_revision", CLASSIFICATION_REVISION.to_string()), ("metric", metric.to_string()),
        ("folder", quote(&folder.to_string())), ("rows", format!("[{rows}]")), ("total", total.encode())];
    if direct_only { frame.push(("direct_files", "true".into())); }
    send(json_map(frame))
}

#[cfg(test)]
mod extension_breakdown_tests {
    use super::*;

    fn fixture() -> Rc<Connection> {
        let db = Connection::open_existing(c":memory:").unwrap();
        db.execute(&schema()).unwrap();
        db
    }

    fn insert(db: &Rc<Connection>, id: u64, parent: u64, name: &str, kind: u64,
              logical: Option<u64>, allocated: Option<u64>) {
        let statement = Statement::new(Rc::clone(db), "INSERT INTO nodes VALUES(?,?,?, ?,NULL,NULL,NULL,?)").unwrap();
        statement.number(1, id).unwrap();
        statement.number(2, parent).unwrap();
        statement.blob(3, Some(name.as_bytes())).unwrap();
        statement.number(4, kind).unwrap();
        let observation = Observation { values: [logical, None, None, allocated], ..Observation::default() };
        let encoded = encode_payload(&payload(&observation)).unwrap();
        statement.blob(5, Some(&encoded)).unwrap();
        statement.done().unwrap();
    }

    #[test]
    fn filters_size_bands_before_counting_and_keeps_unmeasured_names() {
        let db = fixture();
        insert(&db, 1, 0, "Selected", 1, None, None);
        insert(&db, 2, 1, "Report Final.TXT", 0, Some(2_000_000), Some(1));
        insert(&db, 3, 1, "Report Small.txt", 0, Some(80), Some(5));
        insert(&db, 4, 1, "Report Missing.txt", 0, None, None);
        insert(&db, 5, 1, "Report Image.jpg", 0, Some(9_000_000), Some(5));
        insert(&db, 6, 1, "Unrelated.txt", 0, Some(500), Some(2));
        insert(&db, 7, 0, "Report Elsewhere.txt", 0, Some(99), Some(5));
        let query = FilenameQuery::new(b"REPORT").unwrap();
        let filters = LargestFileCriteria {
            filter: Some(LargestFileFilter::Extension("txt")),
            filename: Some(&query),
            minimum_bytes: Some(99),
            size_band: None,
        };
        let (groups, unmeasured, total) = rank_size_bands(Rc::clone(&db), 0, 1, true, filters).unwrap();
        assert_eq!(groups[FileSizeBand::BelowHundredMiB as usize].bytes, 2_000_000);
        assert_eq!(unmeasured.names, 1);
        assert_eq!(total, FileBreakdownTotals { names: 2, unknown: 1, bytes: 2_000_000 });
        let (_, _, allocated) = rank_size_bands(db, 3, 1, true, filters).unwrap();
        assert_eq!(allocated, FileBreakdownTotals { names: 1, unknown: 1, bytes: 0 });
    }

    #[test]
    fn aggregates_exact_extensions_and_totals_within_one_folder() {
        let db = fixture();
        insert(&db, 1, 0, "Selected", 1, None, None);
        insert(&db, 2, 1, "A.tar.GZ", 0, Some(20), Some(5));
        insert(&db, 3, 1, "B.gz", 0, Some(10), Some(1));
        insert(&db, 4, 1, "C.Gz", 0, None, None);
        insert(&db, 5, 1, "Other.MOV", 0, Some(5), Some(2));
        insert(&db, 6, 1, ".hidden", 0, Some(7), Some(3));
        insert(&db, 7, 1, "Unsupported.画像", 0, Some(8), None);
        insert(&db, 8, 1, "Unavailable.only", 0, None, None);
        insert(&db, 9, 0, "Outside.mov", 0, Some(90), Some(30));
        let selected = rank_extensions(Rc::clone(&db), 0, 1, false).unwrap().unwrap();
        assert_eq!(selected.ranked, vec![("gz".into(), FileBreakdownTotals { names: 3, unknown: 1, bytes: 30 }),
            ("mov".into(), FileBreakdownTotals { names: 1, unknown: 0, bytes: 5 })]);
        assert_eq!(selected.without_extension, FileBreakdownTotals { names: 2, unknown: 0, bytes: 15 });
        assert_eq!(selected.remainder, FileBreakdownTotals { names: 1, unknown: 1, bytes: 0 });
        assert_eq!(selected.total, FileBreakdownTotals { names: 7, unknown: 2, bytes: 50 });
        let complete = rank_extensions(Rc::clone(&db), 3, 0, false).unwrap().unwrap();
        assert_eq!(complete.ranked[0], ("mov".into(), FileBreakdownTotals { names: 2, unknown: 0, bytes: 32 }));
        assert_eq!(complete.total, FileBreakdownTotals { names: 8, unknown: 3, bytes: 41 });
        assert!(rank_extensions(db, 0, 2, false).is_err());
    }

    #[test]
    fn bounds_distinct_suffixes_and_keeps_an_exact_remainder() {
        let db = fixture();
        for index in 0..EXTENSION_DISTINCT_LIMIT {
            insert(&db, index as u64 + 1, 0, &format!("File.e{index:04}"), 0, Some(2), Some(4));
        }
        let report = rank_extensions(Rc::clone(&db), 0, 0, false).unwrap().unwrap();
        assert_eq!(report.ranked.len(), EXTENSION_BREAKDOWN_LIMIT);
        assert_eq!(report.ranked.last().unwrap().0, "e0015");
        assert_eq!(report.remainder.bytes, 2 * (EXTENSION_DISTINCT_LIMIT - EXTENSION_BREAKDOWN_LIMIT) as u64);
        insert(&db, EXTENSION_DISTINCT_LIMIT as u64 + 1, 0, "File.overflow", 0, Some(500), Some(1000));
        assert!(rank_extensions(db, 0, 0, false).unwrap().is_none());
    }

    #[test]
    fn groups_every_known_and_unknown_size_in_the_selected_folder_tree() {
        let db = fixture();
        insert(&db, 1, 0, "Selected", 1, None, None);
        insert(&db, 2, 1, "Backups", 1, None, None);
        insert(&db, 3, 1, "First.ZIP", 0, Some(90), Some(1));
        insert(&db, 4, 2, "Second.tar", 0, Some(10), None);
        insert(&db, 5, 1, "Third.mov", 0, Some(5), Some(3));
        insert(&db, 6, 1, "Metadata only", 0, None, None);
        insert(&db, 7, 0, "Outside.sqlite", 0, Some(700), Some(500));
        let (logical, total) = rank_folder_file_types(Rc::clone(&db), 0, 1, false).unwrap();
        assert_eq!(logical, vec![(8, FileBreakdownTotals { names: 2, unknown: 0, bytes: 100 }),
            (6, FileBreakdownTotals { names: 1, unknown: 0, bytes: 5 }),
            (0, FileBreakdownTotals { names: 1, unknown: 1, bytes: 0 })]);
        assert_eq!(total, FileBreakdownTotals { names: 4, unknown: 1, bytes: 105 });
        let (allocated, total) = rank_folder_file_types(Rc::clone(&db), 3, 1, false).unwrap();
        assert_eq!(allocated[0].0, 6);
        assert_eq!(total, FileBreakdownTotals { names: 4, unknown: 2, bytes: 4 });
        let (direct, total) = rank_folder_file_types(Rc::clone(&db), 0, 1, true).unwrap();
        assert_eq!(direct[0], (8, FileBreakdownTotals { names: 1, unknown: 0, bytes: 90 }));
        assert_eq!(total, FileBreakdownTotals { names: 3, unknown: 1, bytes: 95 });
        let root = rank_extensions(Rc::clone(&db), 0, 0, true).unwrap().unwrap();
        assert_eq!(root.ranked, vec![("sqlite".into(), FileBreakdownTotals { names: 1, unknown: 0, bytes: 700 })]);
        let direct = rank_extensions(Rc::clone(&db), 0, 1, true).unwrap().unwrap();
        assert_eq!(direct.ranked.iter().map(|row| row.0.as_str()).collect::<Vec<_>>(), vec!["zip", "mov"]);
        assert_eq!(direct.total, total);
        assert!(rank_folder_file_types(db, 0, 7, true).is_err());
    }
}
