// Each regular name belongs to exactly one direct folder aggregate. Rank those
// aggregates without double-counting the same file in ancestor folders.
fn rank_direct_folders(owner: Rc<Connection>, metric: usize, startup: bool, root: u64, filter: Option<LargestFileFilter<'_>>, limit: usize)
    -> Result<(RankedValues, Value)> {
    if !matches!(metric, 0 | 3) { return Err("store_metric"); }
    let mut ranking = RankedValues { metric, ..Default::default() };
    let mut total = Value::default();
    let mut observe = |folder, value: Value| -> Result<()> {
        let files = u64_at(&value.0, 0);
        if value.entries()? != files || startup && folder == 0 && files != 0 {
            return Err("store_row");
        }
        total.merge(&value)?;
        let offset = 40 + metric * 25;
        if u64_at(&value.0, offset) > 0 && value.0[offset + 24] == 0 {
            ranking.push_with_limit(folder, value, limit)?;
        } else {
            ranking.remainder.merge(&value)?;
        }
        Ok(())
    };
    if let Some(filter) = filter {
        visit_filtered_direct_folders(owner, root, filter, observe)?;
    } else if root == 0 {
        let cursor = Statement::new(owner, "SELECT d.node,n.kind,d.value FROM direct_files d
            JOIN nodes n ON n.id=d.node ORDER BY d.node")?;
        while cursor.row()? {
            if unsafe { super::b06_cancelled() } != 0 { return Err("cancelled"); }
            if cursor.integer(1)? != 1 { return Err("store_row"); }
            observe(cursor.integer(0)?, decode_value(&cursor.bytes(2, 175)?.ok_or("store_row")?)?)?;
        }
    } else {
        page_cursor(Rc::clone(&owner), root, 0)?;
        let start = Statement::new(Rc::clone(&owner), "SELECT value FROM direct_files WHERE node=?")?;
        start.number(1, root)?;
        if start.row()? { observe(root, decode_value(&start.bytes(0, 175)?.ok_or("store_row")?)?)?; }
        visit_stored_branch(owner, root, "SELECT n.id,d.value FROM nodes n INDEXED BY node_page
            LEFT JOIN direct_files d ON d.node=n.id WHERE n.parent=? AND n.kind=1 ORDER BY n.id", |row, _| {
            if let Some(value) = row.bytes(1, 175)? { observe(row.integer(0)?, decode_value(&value)?)?; }
            Ok(true)
        })?;
    }
    Ok((ranking, total))
}

// The unfiltered path uses the materialized direct totals. A filter folds
// one parent at a time over the existing index, without a new catalog or sort.
fn visit_filtered_direct_folders(owner: Rc<Connection>, root: u64, filter: LargestFileFilter<'_>,
                                mut observe: impl FnMut(u64, Value) -> Result<()>) -> Result<()> {
    if matches!(filter, LargestFileFilter::FileType(group) if group >= FILE_TYPE_COUNT) { return Err("store_type"); }
    page_cursor(Rc::clone(&owner), root, 0)?;
    let sql = if root == 0 {
        "SELECT parent,id,name,payload FROM nodes INDEXED BY node_page WHERE parent IS NOT NULL AND kind=0 ORDER BY parent,id"
    } else {
        "SELECT parent,id,name,payload FROM nodes INDEXED BY node_page WHERE parent=? AND kind=0 ORDER BY id"
    };
    let rows = Statement::new(Rc::clone(&owner), sql)?;
    let mut fold = || -> Result<()> {
        let mut parent = None;
        let mut sum = Value::default();
        while rows.row()? {
            if unsafe { super::b06_cancelled() } != 0 { return Err("cancelled"); }
            let folder = rows.integer(0)?;
            let id = rows.integer(1)?;
            let mut name = [0; 255];
            let length = rows.copy_blob(2, &mut name)?.ok_or("store_row")?;
            let name = &name[..length];
            if id <= folder || id >= i64::MAX as u64 || !valid_page_name(name) { return Err("store_row"); }
            if !filter.includes(name) { continue; }
            if parent != Some(folder) {
                if let Some(previous) = parent.replace(folder) {
                    if previous >= folder { return Err("store_row"); }
                    observe(previous, std::mem::take(&mut sum))?;
                }
            }
            let mut encoded = [0; 52];
            let length = rows.copy_blob(3, &mut encoded)?.ok_or("store_row")?;
            let payload = decode_payload(&encoded[..length])?;
            sum.merge(&filtered_value(&payload)?)?;
        }
        if let Some(parent) = parent { observe(parent, sum)?; }
        Ok(())
    };
    if root == 0 { return fold(); }
    let mut visit = |folder| -> Result<()> {
        rows.number(1, folder)?;
        fold()?;
        rows.reset()
    };
    visit(root)?;
    visit_stored_branch(owner, root,
        "SELECT id FROM nodes INDEXED BY node_page WHERE parent=? AND kind=1 ORDER BY id", |row, _| {
            visit(row.integer(0)?)?;
            Ok(true)
        })
}

fn largest_direct_folders(owner: Rc<Connection>, metric: usize, startup: bool, root: u64, filter: Option<LargestFileFilter<'_>>,
                          limit: usize) -> Result<()> {
    let (ranking, total) = rank_direct_folders(Rc::clone(&owner), metric, startup, root, filter, limit)?;
    let mut chunk = Vec::with_capacity(4);
    for (id, value) in &ranking.best {
        if unsafe { super::b06_cancelled() } != 0 { return Err("cancelled"); }
        let (source, path) = if *id == 0 { (0, Vec::new()) } else { ranked_path(Rc::clone(&owner), *id, startup, 1)? };
        chunk.push(json_map(vec![("id", quote(&id.to_string())), ("source", source.to_string()),
            ("path", quote(&base64(&path))), ("value", quote(&base64(&value.0)))]));
        if chunk.len() == 4 {
            send(json_map(vec![("kind", quote("largest_folder_rows")), ("rows", format!("[{}]", chunk.join(",")))]))?;
            chunk.clear();
        }
    }
    if !chunk.is_empty() {
        send(json_map(vec![("kind", quote("largest_folder_rows")), ("rows", format!("[{}]", chunk.join(",")))]))?;
    }
    if unsafe { super::b06_cancelled() } != 0 { return Err("cancelled"); }
    let mut end = vec![("kind", quote("largest_folder_end")), ("revision", "1".into()), ("metric", metric.to_string()),
        ("startup", startup.to_string()), ("count", ranking.best.len().to_string()), ("rankable", quote(&ranking.total.to_string())),
        ("total", quote(&base64(&total.0))), ("remainder", quote(&base64(&ranking.remainder.0)))];
    match filter {
        Some(LargestFileFilter::FileType(group)) => end.push(("file_type", group.to_string())),
        Some(LargestFileFilter::Extension(suffix)) => end.push(("file_extension", quote(suffix))),
        None => (),
    }
    if root != 0 {
        let (source, path) = ranked_path(owner, root, startup, 1)?;
        end.extend([("folder", quote(&root.to_string())), ("folder_source", source.to_string()), ("folder_path", quote(&base64(&path)))]);
    }
    send(json_map(end))
}

#[cfg(test)]
mod largest_folder_tests {
    use super::*;

    fn direct(db: &Rc<Connection>, id: u64, parent: u64, logical: Option<u64>, allocated: Option<u64>) {
        if id != 0 {
            let row = Statement::new(Rc::clone(db), "INSERT INTO nodes VALUES(?,?,?,1,NULL,NULL,NULL,?)").unwrap();
            row.number(1, id).unwrap();
            row.number(2, parent).unwrap();
            row.blob(3, Some(format!("Folder {id}").as_bytes())).unwrap();
            row.blob(4, Some(&encode_payload(&payload(&Observation::default())).unwrap())).unwrap();
            row.done().unwrap();
        }
        let mut row = Value::default();
        put(&mut row.0, 0, 1);
        for (metric, number) in [(0, logical), (3, allocated)] {
            let offset = 40 + metric * 25;
            put(&mut row.0, offset, number.unwrap_or(0));
            put(&mut row.0, offset + 8, u64::from(number.is_none()));
        }
        let sql = Statement::new(Rc::clone(db), "INSERT INTO direct_files VALUES(?,?)").unwrap();
        sql.number(1, id).unwrap();
        sql.blob(2, Some(&encode_value(&row))).unwrap();
        sql.done().unwrap();
    }

    #[test]
    fn ranked_direct_folders_count_only_each_folders_own_files() {
        let db = Connection::open_existing(c":memory:").unwrap();
        db.execute(&schema()).unwrap();
        direct(&db, 0, 0, Some(12), Some(0));
        direct(&db, 1, 0, Some(20), Some(3));
        direct(&db, 2, 1, Some(8), Some(30));
        direct(&db, 3, 0, None, None);
        for index in 4..18 { direct(&db, index, 0, Some(8), Some(1)); }
        let (logical, total) = rank_direct_folders(Rc::clone(&db), 0, false, 0, None, 12).unwrap();
        assert_eq!(logical.total, 17);
        assert_eq!(logical.best.iter().map(|(id, _)| *id).collect::<Vec<_>>(), vec![1,0,2,4,5,6,7,8,9,10,11,12]);
        assert_eq!(u64_at(&total.0, 40), 20 + 12 + 15 * 8);
        assert_eq!(u64_at(&logical.remainder.0, 40), 5 * 8);
        assert_eq!(u64_at(&logical.remainder.0, 48), 1);
        let (allocated, _) = rank_direct_folders(Rc::clone(&db), 3, false, 0, None, 12).unwrap();
        assert_eq!(allocated.total, 16);
        assert_eq!(allocated.best[0].0, 2);
        assert_eq!(allocated.best[1].0, 1);
        let (inside, inside_total) = rank_direct_folders(Rc::clone(&db), 3, false, 1, None, 12).unwrap();
        assert_eq!(inside.best.iter().map(|(id, _)| *id).collect::<Vec<_>>(), vec![2, 1]);
        assert_eq!(u64_at(&inside_total.0, 40 + 3 * 25), 33);
        assert!(rank_direct_folders(Rc::clone(&db), 0, false, 200, None, 12).is_err());
        assert!(rank_direct_folders(db, 3, true, 0, None, 12).is_err());
    }
}
