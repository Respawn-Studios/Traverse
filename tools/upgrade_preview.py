#!/usr/bin/env python3
"""Refresh only the exact owned Preview; preserve old code and uncertain states."""
from __future__ import annotations
import argparse,errno,json,os,plistlib,stat,subprocess,sys
from pathlib import Path
sys.dont_write_bytecode=True
import install_preview as i
p=i.p

def leaves(*names):
    if len(set(names))!=len(names)or any(not x or x in ['.','..']or '/'in x or '\0'in x for x in names):
        raise RuntimeError('Invalid Preview refresh names')

def identity(path):
    value=path.lstat()
    if not stat.S_ISDIR(value.st_mode)or value.st_uid!=os.getuid()or path.resolve()!=path:
        raise RuntimeError('Preview refresh root changed')
    return [value.st_dev,value.st_ino,value.st_mode,value.st_uid]

def occupied(path):return path.exists()or path.is_symlink()

def inspect(parent,stage,final,backup,old,new):
    leaves(stage,final,backup)
    def match(name,wanted):
        path=parent/name
        if not occupied(path):return False
        try:return p.inventory(path)==wanted and bool(identity(path))
        except (RuntimeError,OSError):return False
    if match(final,new)and match(backup,old)and not occupied(parent/stage):return 'published'
    if match(final,old)and match(stage,new)and not occupied(parent/backup):return 'prepared'
    if not occupied(parent/final)and match(stage,new)and match(backup,old):return 'retained'
    return 'uncertain'

def retain_and_publish(parent,stage,final,backup,old,new):
    leaves(stage,final,backup);fd,parent_id=i.pinned_parent(parent)
    try:
        if occupied(parent/backup):raise FileExistsError(errno.EEXIST,'Preview backup occupied')
        if p.inventory(parent/stage)!=new or p.inventory(parent/final)!=old:raise RuntimeError('Preview refresh inventory changed')
        source_id=identity(parent/stage);old_id=identity(parent/final)
        i.flush_stage(parent/stage,new)
        i.fresh_parent(fd,parent,parent_id)
        if identity(parent/stage)!=source_id or identity(parent/final)!=old_id or p.inventory(parent/stage)!=new or p.inventory(parent/final)!=old:
            raise RuntimeError('Preview refresh changed before retention')
        i.publish_exclusive(fd,final,backup);os.fsync(fd)
        if identity(parent/backup)!=old_id or p.inventory(parent/backup)!=old:raise RuntimeError('Retained Preview differs from exact prior install')
        i.fresh_parent(fd,parent,parent_id)
        if identity(parent/stage)!=source_id or p.inventory(parent/stage)!=new or identity(parent/backup)!=old_id or p.inventory(parent/backup)!=old:
            raise RuntimeError('Preview refresh changed before publication')
        i.publish_exclusive(fd,stage,final);os.fsync(fd)
        if identity(parent/final)!=source_id or p.inventory(parent/final)!=new or identity(parent/backup)!=old_id or p.inventory(parent/backup)!=old:
            raise RuntimeError('Published Preview identity/inventory mismatch')
        i.fresh_parent(fd,parent,parent_id)
    finally:os.close(fd)

def has_preview_code(lines,roots):
    return any(line.strip().startswith(str(root)+'/Contents/')for line in lines for root in roots)

def no_running_preview(extra_roots=()):
    lines=subprocess.run(['/bin/ps','-axo','comm='],check=True,capture_output=True,text=True,timeout=10).stdout.splitlines()
    if has_preview_code(lines,(i.DESTINATION,*extra_roots)):
        raise RuntimeError('Quit the exact Preview and drain its workers before refresh or relaunch')

def refresh_native(artifact_path,expected_build):
    """Refresh the current Preview with one rollback, independent of old lineages."""
    import uuid
    import dev
    root=Path(artifact_path).absolute()
    if root.resolve()!=root or root.parent!=dev.BUILD/'previews':raise RuntimeError('Use an exact repo-local Preview artifact')
    proof=json.loads((root/'result.json').read_bytes());source=root/'Traverse Preview.app'
    if proof.get('passed')is not True or proof.get('team')!='CDLNJRG82U' or p.inventory(source)!=proof.get('inventory'):
        raise RuntimeError('Signed Preview artifact changed')
    fields=plistlib.loads((i.DESTINATION/'Contents/Info.plist').read_bytes())
    native_google=proof.get('nativeGoogleDriveSignIn')is True
    native_onedrive=proof.get('nativeOneDriveSignIn')is True
    native_dropbox=proof.get('nativeDropboxSignIn')is True
    native_pcloud=proof.get('nativePCloudSignIn')is True
    next_fields=p.ordinary_preview_info(source/'Contents/Info.plist',allowing_native_connections=native_google or native_onedrive or native_dropbox or native_pcloud)
    for info in [fields,next_fields]:
        if info.get('CFBundleIdentifier')!=p.IDENTIFIER or info.get('MacExplorerDistributionChannel')!=p.CHANNEL:
            raise RuntimeError('Only the separate Preview identity may be refreshed')
    if not p.preview_associations_valid(fields,folder_opening=fields.get('MacExplorerPreviewFolderOpening')=='public-folder-v1') \
        or not p.preview_associations_valid(next_fields,folder_opening=proof.get('folderOpening')is True) \
        or (p.PREVIEW_GOOGLE_CLIENT_KEY in next_fields)!=native_google \
        or (p.PREVIEW_ONEDRIVE_CLIENT_KEY in next_fields)!=native_onedrive \
        or (p.PREVIEW_DROPBOX_APP_KEY in next_fields)!=native_dropbox \
        or (p.PREVIEW_PCLOUD_CLIENT_KEY in next_fields)!=native_pcloud:
        raise RuntimeError('Preview folder or URL association policy mismatch')
    if fields.get('CFBundleVersion')!=expected_build or fields.get('MacExplorerReviewCase')!=proof['profileCase'] \
        or fields.get('MacExplorerReviewStorage')!=next_fields.get('MacExplorerReviewStorage'):
        raise RuntimeError('Preserve the exact existing Preview/profile; inspect a mismatched install')
    no_running_preview()
    p.command(['codesign','--verify','--strict','--deep',str(source)])
    p.command(['codesign','--verify','--strict','--deep',str(i.DESTINATION)])
    old=p.inventory(i.DESTINATION);new=proof['inventory'];production=i.production_snapshot()
    tag=str(uuid.uuid4()).upper();stage='.Traverse Preview-stage-'+tag+'.app';backup='.Traverse Preview-rollback-'+expected_build+'-'+tag+'.app'
    receipt=dict(passed=False,stage=stage,backup=backup,destination=str(i.DESTINATION),oldBuild=expected_build,
        newBuild=proof['build'],profileCase=proof['profileCase'],productionBefore=production,oldInventory=old,newInventory=new)
    report=root/'install.json'
    if report.exists():raise RuntimeError('Preserve the existing install result')
    try:
        p.command(['/usr/bin/ditto','--rsrc','--extattr',str(source),str(i.DESTINATION.parent/stage)])
        p.command(['codesign','--verify','--strict','--deep',str(i.DESTINATION.parent/stage)])
        no_running_preview()
        retain_and_publish(i.DESTINATION.parent,stage,i.DESTINATION.name,backup,old,new)
        receipt['passed']=i.production_snapshot()==production
        if not receipt['passed']:raise RuntimeError('Protected Traverse changed during Preview refresh')
        import shutil
        for stale in i.DESTINATION.parent.iterdir():
            if stale.name != backup and stale.name.startswith('.Traverse Preview-rollback-') and stale.name.endswith('.app'):
                shutil.rmtree(stale, ignore_errors=True)
    finally:
        receipt['observedState']=inspect(i.DESTINATION.parent,stage,i.DESTINATION.name,backup,old,new)
        report.write_text(json.dumps(receipt,indent=2)+'\n')
    print(json.dumps({k:receipt[k]for k in ['passed','oldBuild','newBuild','observedState','profileCase']}),flush=True)

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--native-artifact', required=True, metavar='ARTIFACT_DIRECTORY',
                        help='The packaged build directory containing result.json and Traverse Preview.app.')
    parser.add_argument('--expected-current-build', '--expected-build', dest='expected_build', required=True,
                        help='Build number of the installed Preview being replaced.')
    args = parser.parse_args()
    refresh_native(args.native_artifact, args.expected_build)


if __name__ == '__main__':
    main()
