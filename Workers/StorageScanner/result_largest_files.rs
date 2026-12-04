// Source-free ranking with a fixed-size heap and optional indexed folder walk.
// No ingestion/index/schema change, SQL temporary sort or source descriptor.
const LARGEST_FILES_LIMIT:usize=32;
const EXPANDED_LARGEST_FILES_LIMIT: usize = 128;

fn supported_file_suffix(name: &[u8]) -> Option<&[u8]> {
    let dot = name.iter().rposition(|byte| *byte == b'.').filter(|position| *position > 0)?;
    let suffix = &name[dot + 1..];
    is_supported_file_suffix(suffix).then_some(suffix)
}

unsafe extern "C" {
    fn b06_filename_text_create(bytes: *const u8, length: usize) -> *const c_void;
    fn b06_filename_text_contains(name: *const c_void, query: *const c_void) -> c_int;
    fn b06_filename_text_release(value: *const c_void);
    fn b06_result_filename_query(bytes: *mut u8, capacity: usize) -> c_int;
}

struct FilenameText(std::ptr::NonNull<c_void>);
impl FilenameText {
    fn new(bytes: &[u8]) -> Option<Self> {
        // SAFETY: The native function copies the slice synchronously.
        let value = unsafe { b06_filename_text_create(bytes.as_ptr(), bytes.len()) };
        std::ptr::NonNull::new(value.cast_mut()).map(Self)
    }

    fn contains(&self, query: &Self) -> bool {
        // SAFETY: Both live pointers were created by the native wrapper.
        unsafe { b06_filename_text_contains(self.0.as_ptr(), query.0.as_ptr()) != 0 }
    }
}
impl Drop for FilenameText {
    fn drop(&mut self) {
        // SAFETY: Each successful creation is owned by exactly one value.
        unsafe { b06_filename_text_release(self.0.as_ptr()) };
    }
}

struct FilenameQuery {
    bytes: Vec<u8>,
    text: FilenameText,
}
impl FilenameQuery {
    fn from_descriptor() -> Result<Self> {
        let mut bytes = [0; 129];
        // SAFETY: The native reader bounds its write to the supplied array
        // and requires the dedicated, read-only request descriptor.
        let count = unsafe { b06_result_filename_query(bytes.as_mut_ptr(), bytes.len()) };
        if !(1..=128).contains(&count) { return Err("query_name"); }
        Self::new(&bytes[..count as usize])
    }

    fn new(bytes: &[u8]) -> Result<Self> {
        if !(1..=128).contains(&bytes.len()) || bytes.contains(&b'/') { return Err("query_name"); }
        let name = std::str::from_utf8(bytes).map_err(|_| "query_name")?;
        if name.chars().any(char::is_control) || name.trim().is_empty() { return Err("query_name"); }
        let text = FilenameText::new(bytes).ok_or("query_name")?;
        Ok(Self { bytes: bytes.to_vec(), text })
    }

    fn includes(&self, name: &[u8]) -> bool {
        if self.bytes.is_ascii() && name.is_ascii() {
            return name.windows(self.bytes.len()).any(|window| window.eq_ignore_ascii_case(&self.bytes));
        }
        let Some(name) = FilenameText::new(name) else { return false; };
        // Native Unicode case comparison also covers canonically equivalent
        // spellings. The ASCII path avoids allocating for ordinary names.
        name.contains(&self.text)
    }
}

#[derive(Clone, Copy)]
enum LargestFileFilter<'a> {
    FileType(usize),
    Extension(&'a str),
}

impl LargestFileFilter<'_> {
    fn includes(self, name: &[u8]) -> bool {
        match self {
            Self::FileType(group) => file_type(name) == group,
            Self::Extension(NO_SUPPORTED_FILE_EXTENSION) => supported_file_suffix(name).is_none(),
            Self::Extension(suffix) => supported_file_suffix(name)
                .is_some_and(|offered| offered.eq_ignore_ascii_case(suffix.as_bytes())),
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
enum FileSizeBand {
    Empty = 0,
    BelowOneMiB = 1,
    BelowHundredMiB = 2,
    BelowOneGiB = 3,
    AtLeastOneGiB = 4,
}

impl FileSizeBand {
    const ALL: [Self; 5] = [
        Self::Empty, Self::BelowOneMiB, Self::BelowHundredMiB, Self::BelowOneGiB, Self::AtLeastOneGiB,
    ];

    fn from_wire(raw: u64) -> Result<Self> {
        Self::ALL.iter().copied().find(|band| u64::from(*band as u8) == raw).ok_or("store_filter")
    }

    fn of(size: u64) -> Self {
        match size {
            0 => Self::Empty,
            ..=1_048_575 => Self::BelowOneMiB,
            ..=104_857_599 => Self::BelowHundredMiB,
            ..=1_073_741_823 => Self::BelowOneGiB,
            _ => Self::AtLeastOneGiB,
        }
    }
}

#[derive(Clone, Copy, Default)]
struct LargestFileCriteria<'a> {
    filter: Option<LargestFileFilter<'a>>,
    filename: Option<&'a FilenameQuery>,
    minimum_bytes: Option<u64>,
    size_band: Option<FileSizeBand>,
}

impl LargestFileCriteria<'_> {
    fn matches_name(&self, name: &[u8]) -> bool {
        self.filter.is_none_or(|filter| filter.includes(name))
            && self.filename.is_none_or(|query| query.includes(name))
    }

    fn matches_size(&self, amount: u64) -> bool {
        self.minimum_bytes.is_none_or(|minimum| amount >= minimum)
            && self.size_band.is_none_or(|band| band == FileSizeBand::of(amount))
    }
}

struct LargestFileRanking<'a> {
    mode: u8,
    metric: usize,
    criteria: LargestFileCriteria<'a>,
    limit: usize,
    files: std::collections::BinaryHeap<PageRow>,
    known: u64,
    unknown: u64,
    measured_bytes: Option<u64>,
}

impl LargestFileRanking<'_> {
    fn observe(&mut self, cursor: &Statement) -> Result<()> {
        let id = cursor.integer(0)?;
        let mut name = [0; 255];
        let length = cursor.copy_blob(1, &mut name)?.ok_or("store_row")?;
        let name = &name[..length];
        if id == 0 || id >= i64::MAX as u64 || !valid_page_name(name) || cursor.integer(2)? != 0
            || cursor.checked_blob(4, 0)?.is_some() { return Err("store_row"); }
        let mut encoded = [0; 52];
        let length = cursor.copy_blob(3, &mut encoded)?.ok_or("store_row")?;
        let payload = decode_payload(&encoded[..length])?;
        // Validate all metrics even for filtered-out rows; they are part of
        // the same sealed catalog. Hold only the names that reach the heap.
        filtered_value(&payload)?;
        if !self.criteria.matches_name(name) { return Ok(()); }
        let offset = self.metric * 13;
        if payload[offset] != 1 {
            if self.criteria.size_band.is_none() {
                self.unknown = self.unknown.checked_add(1).ok_or("store_overflow")?;
            }
            return Ok(());
        }
        let amount = u64_at(&payload, offset + 1);
        if !self.criteria.matches_size(amount) { return Ok(()); }
        self.known = self.known.checked_add(1).ok_or("store_overflow")?;
        self.measured_bytes = self.measured_bytes.and_then(|total| total.checked_add(amount));
        if self.files.len() < self.limit || self.files.peek().is_some_and(|worst| worst.key.compare_row(Some(amount), name, id).is_gt()) {
            if self.files.len() == self.limit { self.files.pop(); }
            let key = PageKey { mode: self.mode, amount: Some(amount), name: name.to_vec(), id };
            self.files.push(PageRow { key, kind: 0, payload, aggregate: None });
        }
        Ok(())
    }
}

#[cfg(test)]
fn ranked_largest_files(owner: Rc<Connection>, metric: u8, filter: Option<LargestFileFilter<'_>>, folder: u64)
    -> Result<(Vec<PageRow>, u64, u64, Option<u64>)> {
    let criteria = LargestFileCriteria { filter, ..LargestFileCriteria::default() };
    ranked_folder_files(owner, metric, criteria, folder, false, LARGEST_FILES_LIMIT)
}

fn ranked_folder_files(owner: Rc<Connection>, metric: u8, criteria: LargestFileCriteria<'_>, folder: u64,
                       direct: bool, limit: usize)
    -> Result<(Vec<PageRow>, u64, u64, Option<u64>)> {
    let mode = match metric { 0 => 2, 3 => 4, _ => return Err("store_metric") };
    let mut ranking = LargestFileRanking { mode, metric: usize::from(metric), criteria, limit,
        files: std::collections::BinaryHeap::with_capacity(limit), known: 0, unknown: 0, measured_bytes: Some(0) };
    visit_stored_regular_files(owner, folder, direct, |cursor| ranking.observe(cursor))?;
    Ok((ranking.files.into_sorted_vec(), ranking.known, ranking.unknown, ranking.measured_bytes))
}

fn ranked_path(owner:Rc<Connection>,node:u64,startup:bool,first_kind:u64)->Result<(u64,Vec<u8>)> {
    let address = ranked_path_with_parent(owner, node, startup, first_kind)?;
    Ok((address.source, address.path))
}

struct RankedPath {
    source: u64,
    path: Vec<u8>,
    parent: u64,
}

fn ranked_path_with_parent(owner: Rc<Connection>, node: u64, startup: bool, first_kind: u64) -> Result<RankedPath> {
    if node==0 || node>=i64::MAX as u64 || startup && node<=2 && first_kind==0{return Err("store_row");}
    let row=Statement::new(Rc::clone(&owner),"SELECT parent,name,kind FROM nodes WHERE id=?")?;
    let root=Statement::new(owner,"SELECT kind,parent IS NULL,coalesce(parent,0) FROM nodes WHERE id=?")?;
    let mut current=node;let mut names=Vec::new();let mut length=0usize;
    let mut direct_parent = node;
    loop {
        if unsafe{super::b06_cancelled()}!=0{return Err("cancelled");}
        if current==0 || startup && current<=2 {
            if startup && current==0{return Err("store_source");}
            root.number(1,current)?;
            if !root.row()? || root.integer(0)?!=1 || root.integer(1)?!=if current==0{1}else{0} || root.integer(2)?!=0 || root.row()? {return Err("store_source");}
            names.reverse();
            return Ok(RankedPath { source: current, path: names.join(&b'/'), parent: direct_parent });
        }
        if names.len()>=MAX_DEPTH{return Err("store_depth");}
        row.number(1,current)?;if !row.row()?{return Err("store_cursor");}
        let parent=row.integer(0)?;let name=row.bytes(1,255)?.ok_or("store_row")?;let kind=row.integer(2)?;
        if parent>=current || name.is_empty() || name.contains(&0) || name.contains(&47) || name==b"." || name==b".."
            || kind!=if names.is_empty(){first_kind}else{1} {return Err("store_row");}
        if current == node { direct_parent = parent; }
        length=length.checked_add(name.len()+usize::from(!names.is_empty())).ok_or("store_path")?;
        if length>8192{return Err("store_path");}
        names.push(name);if row.row()?{return Err("store_row");}row.reset()?;current=parent;
    }
}
fn largest_files(owner: Rc<Connection>, metric: u8, startup: bool, criteria: LargestFileCriteria<'_>,
                 folder: u64, direct: bool, requested: u64) -> Result<()> {
    let limit = match requested {
        0 => LARGEST_FILES_LIMIT,
        value if cfg!(b06_classification_v4) && value == EXPANDED_LARGEST_FILES_LIMIT as u64 => EXPANDED_LARGEST_FILES_LIMIT,
        _ => return Err("store_filter"),
    };
    let scope = if folder == 0 && !direct { None }
        else if folder == 0 && !startup { Some((0, Vec::new())) }
        else { Some(ranked_path(Rc::clone(&owner), folder, startup, 1)?) };
    let (rows, known, unknown, measured_bytes) = ranked_folder_files(Rc::clone(&owner), metric, criteria, folder, direct, limit)?;
    // Four worst-case 8 KiB raw paths fit inside the 64 KiB frame bound.
    // An expanded query sends at most 32 row frames.
    let mut chunk=Vec::with_capacity(4);
    for row in &rows {
        let RankedPath { source, path, parent } = ranked_path_with_parent(Rc::clone(&owner), row.key.id, startup, 0)?;
        if path.rsplit(|v|*v==47).next()!=Some(row.key.name.as_slice()){return Err("store_row");}
        if direct && parent != folder { return Err("store_parent"); }
        if let Some((selected_source, selected_path)) = &scope {
            if source != *selected_source || !selected_path.is_empty()
                && !path.strip_prefix(selected_path.as_slice()).is_some_and(|tail| tail.first() == Some(&b'/')) {
                return Err("store_parent");
            }
        }
        chunk.push(json_map(vec![("id",quote(&row.key.id.to_string())),("name",quote(&base64(&row.key.name))),
            ("payload",quote(&base64(&row.payload))),("source",source.to_string()),("path",quote(&base64(&path))),
            ("parent", quote(&parent.to_string()))]));
        if chunk.len()==4 {send(json_map(vec![("kind",quote("largest_rows")),("rows",format!("[{}]",chunk.join(",")))]))?;chunk.clear();}
    }
    if !chunk.is_empty(){send(json_map(vec![("kind",quote("largest_rows")),("rows",format!("[{}]",chunk.join(",")))]))?;}
    if unsafe{super::b06_cancelled()}!=0{return Err("cancelled");}
    let mut end=vec![("kind",quote("largest_end")),("largest_files_revision","1".into()),("metric",metric.to_string()),
        ("count",rows.len().to_string()),("rankable",quote(&known.to_string())),("unknown",quote(&unknown.to_string())),("startup",startup.to_string())];
    if limit != LARGEST_FILES_LIMIT { end.push(("rank_limit", limit.to_string())); }
    end.push(("measured_bytes", measured_bytes.map_or_else(|| "null".into(), |total| quote(&total.to_string()))));
    end.push(("parent_links", "true".into()));
    if direct { end.push(("direct_files", "true".into())); }
    if let Some(band) = criteria.size_band { end.push(("size_band", (band as u8).to_string())); }
    append_largest_filter_facts(&mut end, criteria);
    if let Some((source, path)) = scope {
        end.extend([("folder", quote(&folder.to_string())), ("folder_source", source.to_string()), ("folder_path", quote(&base64(&path)))]);
    }
    send(json_map(end))
}

fn append_largest_filter_facts(end: &mut Vec<(&'static str, String)>, criteria: LargestFileCriteria<'_>) {
    if let Some(minimum) = criteria.minimum_bytes { end.push(("minimum_bytes", quote(&minimum.to_string()))); }
    if criteria.filename.is_some() { end.push(("filename_filter", "true".into())); }
    match criteria.filter {
        Some(LargestFileFilter::FileType(group)) => end.push(("file_type", group.to_string())),
        Some(LargestFileFilter::Extension(suffix)) => end.push(("file_extension", quote(suffix))),
        None => (),
    }
}

#[cfg(test)] mod largest_file_tests {
    use super::*;
    fn fixture(count:u64)->Rc<Connection> {
        let db=Connection::open_existing(c":memory:").unwrap();db.execute(&schema()).unwrap();
        let directory=Statement::new(Rc::clone(&db),"INSERT INTO nodes VALUES(1,0,x'466f6c646572',1,NULL,NULL,NULL,?)").unwrap();
        directory.blob(1,Some(&encode_payload(&payload(&Observation::default())).unwrap())).unwrap();directory.done().unwrap();
        let row=Statement::new(Rc::clone(&db),"INSERT INTO nodes VALUES(?,1,?,0,NULL,NULL,NULL,?)").unwrap();
        for index in 0..count {
            row.number(1,index+2).unwrap();row.blob(2,Some(format!("file-{index:06}").as_bytes())).unwrap();
            let o=Observation{object_type:Some(1),values:[Some(index%17);4],..Default::default()};
            row.blob(3,Some(&encode_payload(&payload(&o)).unwrap())).unwrap();row.done().unwrap();
        }db
    }
    #[test] fn exact_boundaries_ties_zero_and_literal_paths() {
        for count in [0,1,31,32,33,700] {
            let db=fixture(count);
            for metric in [0,3] {
                let (rows, known, unknown, measured) = ranked_largest_files(Rc::clone(&db), metric, None, 0).unwrap();
                assert_eq!((rows.len(),known,unknown),(count.min(32) as usize,count,0));
                assert_eq!(measured, Some((0..count).map(|index| index % 17).sum()));
                let mut literal=(0..count).map(|n|(n%17,format!("file-{n:06}"),n+2)).collect::<Vec<_>>();
                literal.sort_by(|a,b|b.0.cmp(&a.0).then_with(||a.1.cmp(&b.1)).then_with(||a.2.cmp(&b.2)));literal.truncate(32);
                assert_eq!(rows.iter().map(|v|(v.key.amount.unwrap(),String::from_utf8(v.key.name.clone()).unwrap(),v.key.id)).collect::<Vec<_>>(),literal);
                for row in rows {
                    let RankedPath { source, path, parent } = ranked_path_with_parent(Rc::clone(&db), row.key.id, false, 0).unwrap();
                    assert_eq!((source, parent), (0, 1));
                    assert_eq!(path,[b"Folder/".as_slice(),row.key.name.as_slice()].concat());
                }
            }
        }
    }
    #[test] fn missing_values_raw_names_bad_rows_and_startup_sources() {
        let db=fixture(2);
        let update=Statement::new(Rc::clone(&db),"UPDATE nodes SET payload=? WHERE id=2").unwrap();
        update.blob(1,Some(&encode_payload(&payload(&Observation{object_type:Some(1),values:[None;4],..Default::default()})).unwrap())).unwrap();update.done().unwrap();
        let (rows, known, unknown, measured) = ranked_largest_files(Rc::clone(&db), 0, None, 0).unwrap();
        assert_eq!((rows.len(), known, unknown, measured), (1, 1, 1, Some(1)));
        assert!(ranked_largest_files(Rc::clone(&db),1,None,0).is_err());
        db.execute("UPDATE nodes SET name=x'ff' WHERE id=3").unwrap();
        assert_eq!(ranked_path(Rc::clone(&db),3,false,0).unwrap().1,b"Folder/\xff");
        assert_eq!(ranked_path(Rc::clone(&db),3,true,0).unwrap().0,1);
        assert!(ranked_path(Rc::clone(&db),2,true,0).is_err());
        assert!(ranked_path(Rc::clone(&db),0,false,0).is_err());assert!(ranked_path(Rc::clone(&db),99,false,0).is_err());
        let invalid=Statement::new(Rc::clone(&db),"UPDATE nodes SET payload=? WHERE id=3").unwrap();
        let mut bytes=encode_payload(&payload(&Observation::default())).unwrap();bytes[0]=255;
        invalid.blob(1,Some(&bytes)).unwrap();invalid.done().unwrap();
        assert!(ranked_largest_files(Rc::clone(&db),0,None,0).is_err());
        assert!(ranked_largest_files(db,0,Some(LargestFileFilter::Extension("zip")),0).is_err());
    }

    #[test]
    fn expanded_ranking_has_the_same_prefix_and_counts_in_either_scope() {
        for count in [0, 31, 32, 127, 128, 129, 400] {
            let db = fixture(count);
            for direct in [false, true] {
                let filter = FilenameQuery::new(b"file-000").unwrap();
                let criteria = LargestFileCriteria { filename: Some(&filter), ..LargestFileCriteria::default() };
                let (first, known, unknown, measured) = ranked_folder_files(Rc::clone(&db), 0, criteria, 1, direct, LARGEST_FILES_LIMIT).unwrap();
                let (expanded, all, missing, total) = ranked_folder_files(Rc::clone(&db), 0, criteria, 1, direct, EXPANDED_LARGEST_FILES_LIMIT).unwrap();
                assert_eq!((known, unknown, measured), (all, missing, total));
                assert_eq!(known, count);
                assert_eq!(expanded.len(), count.min(EXPANDED_LARGEST_FILES_LIMIT as u64) as usize);
                assert!(first.iter().zip(&expanded).all(|(old, new)| old.key.id == new.key.id));
            }
        }
    }
    #[test] fn large_catalog_retains_only_thirty_two_rows() {
        let db = fixture(100_000);
        for folder in [0, 1] {
            let (rows, known, unknown, measured) = ranked_largest_files(Rc::clone(&db), 3, None, folder).unwrap();
            assert_eq!((rows.len(), known, unknown), (32, 100_000, 0));
            assert_eq!(measured, Some((0..100_000).map(|index| index % 17).sum()));
            assert!(rows.windows(2).all(|pair| pair[0].key < pair[1].key));
        }
    }

    #[test]
    fn filename_queries_match_unicode_and_the_requested_scope() {
        let query = FilenameQuery::new("RÉSUMÉ".as_bytes()).unwrap();
        assert!(query.includes("My re\u{301}sume\u{301}.txt".as_bytes()));
        assert!(!query.includes("Photo.txt".as_bytes()));
        assert!(!query.includes(b"resume.txt\xff"));
        for invalid in [b"".as_slice(), b"A/B", b"\0", b"word\nword", b"   ", &[b'x'; 129]] {
            assert!(FilenameQuery::new(invalid).is_err());
        }
        let db = fixture(5_000);
        let suffix = FilenameQuery::new(b"FILE-00001").unwrap();
        for folder in [0, 1] {
            let criteria = LargestFileCriteria { filename: Some(&suffix), ..LargestFileCriteria::default() };
            let (rows, known, unknown, measured) = ranked_folder_files(Rc::clone(&db), 0,
                criteria, folder, false, LARGEST_FILES_LIMIT).unwrap();
            assert_eq!((rows.len(), known, unknown), (10, 10, 0));
            assert_eq!(measured, Some((10..20).map(|i| i % 17).sum()));
        }
    }

    #[test]
    fn scope_walks_descendants_and_reuses_the_next_sibling_cursor() {
        let db = fixture(0);
        let insert = Statement::new(Rc::clone(&db), "INSERT INTO nodes VALUES(?,?,?,?,NULL,NULL,NULL,?)").unwrap();
        for (id, parent, name, kind, size) in [
            (2, 0, "Folder outside", 1, None), (3, 1, "First", 1, None), (4, 3, "large.mp4", 0, Some(20)),
            (5, 1, "Next", 1, None), (6, 2, "largest.mp4", 0, Some(999)), (7, 5, "small.mp4", 0, Some(3)),
            (8, 5, "unmeasured.mp4", 0, None), (9, 1, "image.png", 0, Some(99)), (10, 1, "Empty", 1, None),
        ] {
            insert.number(1, id).unwrap();
            insert.number(2, parent).unwrap();
            insert.blob(3, Some(name.as_bytes())).unwrap();
            insert.number(4, kind).unwrap();
            let facts = Observation { object_type: Some(if kind == 0 { 1 } else { 2 }), values: [size; 4], ..Default::default() };
            insert.blob(5, Some(&encode_payload(&payload(&facts)).unwrap())).unwrap();
            insert.done().unwrap();
        }
        let (rows, known, unknown, measured) = ranked_largest_files(Rc::clone(&db), 0, Some(LargestFileFilter::FileType(6)), 1).unwrap();
        assert_eq!((known, unknown, measured), (2, 1, Some(23)));
        assert_eq!(rows.iter().map(|row| row.key.id).collect::<Vec<_>>(), [4, 7]);
        let (immediate, known, unknown, measured) =
            ranked_folder_files(Rc::clone(&db), 0, LargestFileCriteria::default(), 1, true, LARGEST_FILES_LIMIT).unwrap();
        assert_eq!((known, unknown, measured), (1, 0, Some(99)));
        assert_eq!(immediate.iter().map(|row| row.key.id).collect::<Vec<_>>(), [9]);
        let minimum = LargestFileCriteria { minimum_bytes: Some(20), ..LargestFileCriteria::default() };
        let (filtered, known, unknown, measured) = ranked_folder_files(Rc::clone(&db), 0, minimum, 1, false, EXPANDED_LARGEST_FILES_LIMIT).unwrap();
        assert_eq!((known, unknown, measured), (2, 1, Some(119)));
        assert_eq!(filtered.iter().map(|row| row.key.id).collect::<Vec<_>>(), [9, 4]);
        let minimum = LargestFileCriteria { minimum_bytes: Some(99), ..LargestFileCriteria::default() };
        let (direct, known, unknown, measured) = ranked_folder_files(Rc::clone(&db), 3, minimum, 1, true, LARGEST_FILES_LIMIT).unwrap();
        assert_eq!((known, unknown, measured), (1, 0, Some(99)));
        assert_eq!(direct.iter().map(|row| row.key.id).collect::<Vec<_>>(), [9]);
        let name = FilenameQuery::new(b".MP4").unwrap();
        for filter in [None, Some(LargestFileFilter::FileType(6)), Some(LargestFileFilter::Extension("mp4"))] {
            let both = LargestFileCriteria { filter, filename: Some(&name), minimum_bytes: Some(20), ..LargestFileCriteria::default() };
            let (files, known, unknown, measured) = ranked_folder_files(Rc::clone(&db), 0, both, 1, false, LARGEST_FILES_LIMIT).unwrap();
            assert_eq!((known, unknown, measured), (1, 1, Some(20)));
            assert_eq!(files.iter().map(|row| row.key.id).collect::<Vec<_>>(), [4]);
        }
        assert!(ranked_folder_files(Rc::clone(&db), 0, LargestFileCriteria::default(), 0, true, LARGEST_FILES_LIMIT).unwrap().0.is_empty());
        assert_eq!(ranked_path(Rc::clone(&db), 1, false, 1).unwrap(), (0, b"Folder".to_vec()));
        assert_eq!(ranked_path(Rc::clone(&db), 3, false, 1).unwrap(), (0, b"Folder/First".to_vec()));
        let (empty, known, unknown, measured) = ranked_largest_files(Rc::clone(&db), 0, None, 10).unwrap();
        assert!(empty.is_empty());
        assert_eq!((known, unknown, measured), (0, 0, Some(0)));
        assert!(ranked_largest_files(Rc::clone(&db), 0, None, 6).is_err());
        assert!(ranked_largest_files(db, 0, None, 66).is_err());
    }

    #[test]
    fn combined_filters_rank_before_the_limit_and_keep_matching_unknowns() {
        let db = fixture(300);
        db.execute("UPDATE nodes SET name=CAST('other-' || id || '.mov' AS BLOB) WHERE id >= 8;
                    UPDATE nodes SET name=x'47524F572E4D4F56' WHERE id=3;
                    UPDATE nodes SET name=x'67726F772E747874' WHERE id=5;
                    UPDATE nodes SET name=x'67726F772D6D697373696E672E6D6F76' WHERE id=6;
                    UPDATE nodes SET name=x'67726F772D736D616C6C2E6D6F76' WHERE id=2;
                    UPDATE nodes SET name=x'67726F772D656C736577686572652E6D6F76',parent=0 WHERE id=7").unwrap();
        let update = Statement::new(Rc::clone(&db), "UPDATE nodes SET payload=? WHERE id=6").unwrap();
        let facts = Observation { object_type: Some(1), values: [None; 4], ..Default::default() };
        update.blob(1, Some(&encode_payload(&payload(&facts)).unwrap())).unwrap();
        update.done().unwrap();

        let query = FilenameQuery::new(b"grow").unwrap();
        for metric in [0, 3] {
            for classification in [LargestFileFilter::Extension("mov"), LargestFileFilter::FileType(6)] {
                let criteria = LargestFileCriteria { filter: Some(classification), filename: Some(&query), minimum_bytes: Some(1), ..LargestFileCriteria::default() };
                for limit in [LARGEST_FILES_LIMIT, EXPANDED_LARGEST_FILES_LIMIT] {
                    let (rows, known, unknown, measured) = ranked_folder_files(Rc::clone(&db), metric, criteria, 1, true, limit).unwrap();
                    assert_eq!((known, unknown, measured), (1, 1, Some(1)));
                    assert_eq!(rows.iter().map(|row| row.key.id).collect::<Vec<_>>(), [3]);
                }
            }
        }
    }
    #[test]
    fn filters_before_ranking_and_counts_only_the_chosen_type() {
        let db = fixture(100);
        db.execute("UPDATE nodes SET name=x'736D616C6C2E4D5034' WHERE id=3;
                    UPDATE nodes SET name=x'6C61726765722E6D6F76' WHERE id=11;
                    UPDATE nodes SET name=x'FF2E6D7034' WHERE id=31").unwrap();
        let update = Statement::new(Rc::clone(&db), "UPDATE nodes SET payload=? WHERE id=31").unwrap();
        let unknown = encode_payload(&payload(&Observation {
            object_type: Some(1), values: [None; 4], ..Default::default()
        })).unwrap();
        update.blob(1, Some(&unknown)).unwrap();
        update.done().unwrap();

        for metric in [0, 3] {
            let (rows, known, unknown, measured) = ranked_largest_files(Rc::clone(&db), metric, Some(LargestFileFilter::FileType(6)), 0).unwrap();
            assert_eq!((known, unknown, measured), (2, 1, Some(10)));
            assert_eq!(rows.iter().map(|row| row.key.id).collect::<Vec<_>>(), [11, 3]);
        }
        let (rows, known, unknown, measured) = ranked_largest_files(db, 0, Some(LargestFileFilter::FileType(4)), 0).unwrap();
        assert!(rows.is_empty());
        assert_eq!((known, unknown, measured), (0, 0, Some(0)));
    }

    #[test]
    fn extension_is_exact_case_insensitive_and_respects_folder_scope() {
        let db = fixture(6);
        for (id, name) in [(2, b"archive.tar.GZ".as_slice()), (3, b".gz"), (4, b"x.mov"),
            (5, b"x.gzip"), (6, b"x.gz.tmp"), (7, b"\xff.gz")] {
            let update = Statement::new(Rc::clone(&db), "UPDATE nodes SET name=? WHERE id=?").unwrap();
            update.blob(1, Some(name)).unwrap();
            update.number(2, id).unwrap();
            update.done().unwrap();
        }
        db.execute("UPDATE nodes SET parent=0 WHERE id=7").unwrap();
        for (folder, expected) in [(0, vec![7, 2]), (1, vec![2])] {
            let (rows, known, unknown, measured) = ranked_largest_files(Rc::clone(&db), 0,
                Some(LargestFileFilter::Extension("gz")), folder).unwrap();
            assert_eq!((known, unknown), (expected.len() as u64, 0));
            assert_eq!(measured, Some(if folder == 0 { 5 } else { 0 }));
            assert_eq!(rows.iter().map(|row| row.key.id).collect::<Vec<_>>(), expected);
        }
    }
    #[test]
    fn a_size_overflow_keeps_the_ranking_and_withholds_only_the_total() {
        let db = fixture(2);
        let update = Statement::new(Rc::clone(&db), "UPDATE nodes SET payload=? WHERE id=2").unwrap();
        let facts = Observation { object_type: Some(1), values: [Some(u64::MAX); 4], ..Default::default() };
        update.blob(1, Some(&encode_payload(&payload(&facts)).unwrap())).unwrap();
        update.done().unwrap();
        let (rows, known, unknown, measured) = ranked_largest_files(db, 0, None, 0).unwrap();
        assert_eq!((rows.len(), known, unknown, measured), (2, 2, 0, None));
    }
    #[test] fn startup_sources_and_bad_ancestor_kind_are_explicit() {
        let db=fixture(0);let p=encode_payload(&payload(&Observation::default())).unwrap();
        let row=Statement::new(Rc::clone(&db),"INSERT INTO nodes VALUES(?,?,?,?,NULL,NULL,NULL,?)").unwrap();
        for (id,parent,name,kind) in [(2,0,b"Unrelated label".as_slice(),1),(3,1,b"Data file".as_slice(),0),(4,2,b"System file".as_slice(),0)] {
            row.number(1,id).unwrap();row.number(2,parent).unwrap();row.blob(3,Some(name)).unwrap();row.number(4,kind).unwrap();row.blob(5,Some(&p)).unwrap();row.done().unwrap();
        }
        assert_eq!(ranked_path(Rc::clone(&db),3,true,0).unwrap(),(1,b"Data file".to_vec()));
        assert_eq!(ranked_path(Rc::clone(&db),4,true,0).unwrap(),(2,b"System file".to_vec()));
        db.execute("UPDATE nodes SET kind=0 WHERE id=1").unwrap();assert!(ranked_path(db,3,true,0).is_err());
        // Source roots are explicit catalog boundaries; an ordinary non-root
        // ancestor must still be a directory.
        let db=fixture(1);db.execute("UPDATE nodes SET kind=0 WHERE id=1").unwrap();assert!(ranked_path(db,2,false,0).is_err());
    }
    #[test] fn exact_path_byte_limit_does_not_charge_an_extra_separator() {
        let db=Connection::open_existing(c":memory:").unwrap();db.execute(&schema()).unwrap();
        let row=Statement::new(Rc::clone(&db),"INSERT INTO nodes VALUES(?,?,?,?,NULL,NULL,NULL,?)").unwrap();
        let p=encode_payload(&payload(&Observation::default())).unwrap();
        for id in 1..=33 {
            let name=if id==1{vec![b'a']}else{vec![if id==33{b'c'}else{b'b'};if id==33{254}else{255}]};
            row.number(1,id).unwrap();row.number(2,id-1).unwrap();row.blob(3,Some(&name)).unwrap();row.number(4,if id==33{0}else{1}).unwrap();row.blob(5,Some(&p)).unwrap();row.done().unwrap();
        }
        assert_eq!(ranked_path(Rc::clone(&db),33,false,0).unwrap().1.len(),8192);
        let update=Statement::new(Rc::clone(&db),"UPDATE nodes SET name=? WHERE id=33").unwrap();update.blob(1,Some(&vec![b'c';255])).unwrap();update.done().unwrap();
        assert!(ranked_path(db,33,false,0).is_err());
    }
}
