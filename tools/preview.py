#!/usr/bin/env python3
"""Package an explicitly separate local review app; never publish or migrate."""
from __future__ import annotations
import argparse,hashlib,json,os,plistlib,re,shutil,stat,subprocess,sys,uuid
import tarfile
from pathlib import Path
sys.dont_write_bytecode=True
import development as d
import build_storage_worker as scanner
from distribution.artifact_files import read
from distribution.release_candidate import (PREVIEW_CLOUD_CLIENT_KEYS, PREVIEW_DROPBOX_APP_KEY,
 PREVIEW_GOOGLE_CLIENT_KEY, PREVIEW_ONEDRIVE_CLIENT_KEY, PREVIEW_PCLOUD_CLIENT_KEY, development_cloud_pilots_absent)
from folder_services import descriptor as folder_service_descriptor, valid as folder_services_valid

IDENTIFIER='local.macexplorer.preview'
CHANNEL='development-preview'
REPOSITORY_PROFILE_PACKET='traverse-preview-profile-v1'
FOLDER_DOCUMENT_TYPES=[dict(CFBundleTypeName='Folder',CFBundleTypeRole='Viewer',
 LSHandlerRank='Alternate',LSItemContentTypes=['public.folder'])]
FOLDER_SERVICES=folder_service_descriptor('Traverse Preview')

def preview_folder_services_valid(fields):
 """Older packages may omit the service; a present service is exactly folder-only."""
 return folder_services_valid(fields,preview=True)

def ordinary_preview_info(path,*,allowing_native_connections=False):
 info = plistlib.loads(read(path, 1 << 20))
 if not development_cloud_pilots_absent(info) or not allowing_native_connections and not PREVIEW_CLOUD_CLIENT_KEYS.isdisjoint(info):
  raise RuntimeError('Cloud pilot configuration is present in the Preview input')
 return info

def google_preview_url_types(client_id):
 if not isinstance(client_id,str) or len(client_id)>255 \
  or not re.fullmatch(r'[a-z0-9-]+\.apps\.googleusercontent\.com',client_id):
  raise ValueError('A valid public native Google client ID is required')
 scheme='.'.join(reversed(client_id.split('.')))
 return [dict(CFBundleURLName=IDENTIFIER+'.google-drive',CFBundleURLSchemes=[scheme])]

def onedrive_preview_url_types(client_id):
 if not isinstance(client_id,str) or not re.fullmatch(r'[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}',client_id) \
  or uuid.UUID(client_id).int==0:
  raise ValueError('A valid public Microsoft application ID is required')
 return [dict(CFBundleURLName=IDENTIFIER+'.onedrive',CFBundleURLSchemes=['msauth.'+IDENTIFIER])]

def dropbox_preview_url_types(app_key):
 if not isinstance(app_key,str) or not re.fullmatch(r'[A-Za-z0-9]{8,64}',app_key):
  raise ValueError('A valid public Dropbox app key is required')
 return [dict(CFBundleURLName=IDENTIFIER+'.dropbox',CFBundleURLSchemes=['db-'+app_key.lower()])]

def pcloud_preview_url_types(client_key):
 if not isinstance(client_key,str) or not re.fullmatch(r'[A-Za-z0-9]{8,64}',client_key):
  raise ValueError('A valid public pCloud client key is required')
 return [dict(CFBundleURLName=IDENTIFIER+'.pcloud',CFBundleURLSchemes=['pclsdk-w-'+client_key.lower()])]

def preview_oauth_url_types(info):
 expected=[]
 if PREVIEW_GOOGLE_CLIENT_KEY in info:expected+=google_preview_url_types(info[PREVIEW_GOOGLE_CLIENT_KEY])
 if PREVIEW_ONEDRIVE_CLIENT_KEY in info:expected+=onedrive_preview_url_types(info[PREVIEW_ONEDRIVE_CLIENT_KEY])
 if PREVIEW_DROPBOX_APP_KEY in info:expected+=dropbox_preview_url_types(info[PREVIEW_DROPBOX_APP_KEY])
 if PREVIEW_PCLOUD_CLIENT_KEY in info:expected+=pcloud_preview_url_types(info[PREVIEW_PCLOUD_CLIENT_KEY])
 return expected

def preview_associations_valid(fields,*,folder_opening=False):
 """Only the folder Viewer/Service and callback schemes for configured providers."""
 try:expected_urls=preview_oauth_url_types(fields)
 except ValueError:return False
 if expected_urls:
  if fields.get('CFBundleURLTypes')!=expected_urls:return False
 elif 'CFBundleURLTypes'in fields:return False
 if not preview_folder_services_valid(fields):return False
 if not folder_opening:
  return 'CFBundleDocumentTypes'not in fields and 'MacExplorerPreviewFolderOpening'not in fields \
   and 'MacExplorerPreviewFolderServices'not in fields and 'NSServices'not in fields
 return fields.get('MacExplorerPreviewFolderOpening')=='public-folder-v1' \
  and fields.get('CFBundleDocumentTypes')==FOLDER_DOCUMENT_TYPES

ROLE_IDS={'smb-browser-worker':'local.macexplorer.smb.browser',
 'smb-resolver-worker':'local.macexplorer.smb.resolver','sftp-metadata-worker':'local.macexplorer.sftp.metadata',
 'storage-scanner-worker':'local.macexplorer.storage.scanner'}
SCANNER_PROVENANCE='StorageScannerProvenance.json'
SCANNER_INFO_KEY='MacExplorerScannerProvenance'
SCANNER_FORMAT='preview-scanner-v1'
MAX_PREVIEW_BUNDLE_BYTES = 192 << 20

def scanner_input_digest(proof):
 return hashlib.sha256(json.dumps(proof['input'],sort_keys=True,separators=(',',':')).encode()).hexdigest()

def scanner_signing_input(signer,team):
 if not re.fullmatch(r'[0-9a-fA-F]{40}',signer)or team!='CDLNJRG82U':
  raise RuntimeError('Exact Preview scanner signer required')
 return dict(identity=signer.upper(),team=team,identifier=ROLE_IDS['storage-scanner-worker'],
  timestamp='none',runtime=False,entitlements=None,codesignSHA256=d.digest(Path('/usr/bin/codesign')))

def scanner_donor(installed,proof,profile_case,signing):
 """Only a parent-sealed previous Preview can donate exact signed scanner bytes."""
 for parent in [installed,installed/'Contents',installed/'Contents/Helpers',installed/'Contents/Resources']:
  if parent.is_symlink()or parent.resolve()!=parent or not parent.is_dir():
   raise RuntimeError('Redirected installed scanner container')
 command(['/usr/bin/codesign','--verify','--strict','--deep',str(installed)])
 status=command(['/usr/bin/codesign','-d','--verbose=4',str(installed)]).stderr.decode('utf-8','replace').splitlines()
 fields=dict(line.split('=',1)for line in status if'='in line)
 if fields.get('Identifier')!=IDENTIFIER or fields.get('TeamIdentifier')!=signing['team'] \
   or fields.get('Signature')=='adhoc' or not any(line.startswith('Authority=Apple Development: ')for line in status):
  raise RuntimeError('Installed scanner parent signing identity changed')
 info=plistlib.loads((installed/'Contents/Info.plist').read_bytes())
 if info.get('CFBundleIdentifier')!=IDENTIFIER or info.get('MacExplorerDistributionChannel')!=CHANNEL \
   or info.get('MacExplorerReviewCase')!=profile_case:
  raise RuntimeError('Installed scanner donor is not the exact Preview profile')
 manifest=installed/'Contents/Resources'/SCANNER_PROVENANCE
 if not manifest.exists()and not manifest.is_symlink():
  if SCANNER_INFO_KEY in info:raise RuntimeError('Installed scanner marker has no provenance')
  return None
 if info.get(SCANNER_INFO_KEY)!=SCANNER_FORMAT:
  raise RuntimeError('Installed scanner provenance marker changed')
 facts=manifest.lstat()
 if not stat.S_ISREG(facts.st_mode)or facts.st_uid!=os.getuid()or facts.st_nlink!=1 or facts.st_size>32768:
  raise RuntimeError('Unsafe installed scanner provenance')
 value=json.loads(manifest.read_bytes())
 if value.get('format')!=SCANNER_FORMAT or value.get('profileCase')!=profile_case \
   or value.get('version')!=info.get('CFBundleShortVersionString') or value.get('build')!=info.get('CFBundleVersion'):
  raise RuntimeError('Installed scanner provenance does not match its sealed app')
 helper=installed/'Contents/Helpers/storage-scanner-worker'
 scanner.regular(helper)
 if value.get('helperSHA256')!=d.digest(helper):
  raise RuntimeError('Installed scanner helper changed after provenance sealing')
 scanner.signed_facts(helper,identifier=signing['identifier'],team=signing['team'],adhoc=False,runtime=False)
 if value.get('inputSHA256')!=scanner_input_digest(proof)or value.get('binarySHA256')!=proof['binary_sha256'] \
   or value.get('signing')!=signing:
  return None
 return helper,value['helperSHA256']

def copy_scanner_donor(donor,target,expected_sha):
 """Copy only the pinned regular donor into this new package, with no path-following read."""
 before=scanner.regular(donor);destination=scanner.regular(target)
 source_fd=os.open(donor,os.O_RDONLY|os.O_CLOEXEC|os.O_NOFOLLOW)
 try:
  opened=os.fstat(source_fd)
  if (opened.st_dev,opened.st_ino,opened.st_size,opened.st_mtime_ns,opened.st_ctime_ns)!=(before.st_dev,before.st_ino,before.st_size,before.st_mtime_ns,before.st_ctime_ns):
   raise RuntimeError('Scanner donor changed before copy')
  target_fd=os.open(target,os.O_WRONLY|os.O_CLOEXEC|os.O_NOFOLLOW)
  try:
   current=os.fstat(target_fd)
   if (current.st_dev,current.st_ino)!=(destination.st_dev,destination.st_ino):
    raise RuntimeError('Scanner package target changed before copy')
   os.ftruncate(target_fd,0);digest=hashlib.sha256();remaining=before.st_size
   while remaining:
    block=os.read(source_fd,min(65536,remaining))
    if not block:raise RuntimeError('Scanner donor ended during copy')
    digest.update(block);remaining-=len(block)
    view=memoryview(block)
    while view:
     written=os.write(target_fd,view)
     if written<=0:raise RuntimeError('Scanner package write stopped')
     view=view[written:]
   if os.read(source_fd,1)or digest.hexdigest()!=expected_sha:
    raise RuntimeError('Scanner donor content changed during copy')
   os.fsync(target_fd)
  finally:os.close(target_fd)
  after=os.fstat(source_fd);named=scanner.regular(donor)
  if (after.st_dev,after.st_ino,after.st_size,after.st_mtime_ns,after.st_ctime_ns)!=(before.st_dev,before.st_ino,before.st_size,before.st_mtime_ns,before.st_ctime_ns) \
    or (named.st_dev,named.st_ino)!=(before.st_dev,before.st_ino)or d.digest(target)!=expected_sha:
   raise RuntimeError('Scanner donor/package changed during copy')
 finally:os.close(source_fd)

def seal_scanner(app,signer,team,proof,donor,profile_case,version,build):
 for parent in [app,app/'Contents',app/'Contents/Helpers',app/'Contents/Resources']:
  if parent.is_symlink()or parent.resolve()!=parent or not parent.is_dir():
   raise RuntimeError('Redirected scanner package container')
 helper=app/'Contents/Helpers/storage-scanner-worker'
 if not helper.is_file()or helper.is_symlink()or helper.stat().st_nlink!=1:
  raise RuntimeError('Review scanner helper missing or shared')
 signing=scanner_signing_input(signer,team)
 if donor is None:
  command(['/usr/bin/codesign','--force','--sign',signer,'--timestamp=none','--identifier',signing['identifier'],str(helper)])
 else:
  copy_scanner_donor(donor[0],helper,donor[1])
 scanner.signed_facts(helper,identifier=signing['identifier'],team=team,adhoc=False,runtime=False)
 manifest=app/'Contents/Resources'/SCANNER_PROVENANCE
 if manifest.exists()or manifest.is_symlink():raise RuntimeError('Scanner provenance already occupies new package')
 manifest.write_text(json.dumps(dict(format=SCANNER_FORMAT,profileCase=profile_case,
  version=version,build=build,inputSHA256=scanner_input_digest(proof),binarySHA256=proof['binary_sha256'],
  signing=signing,helperSHA256=d.digest(helper)),sort_keys=True,indent=2)+'\n')
 return donor is not None

def checked_case(tag,action=None):
 if str(uuid.UUID(tag)).upper()!=tag:raise RuntimeError('Canonical review case required')
 root=d.ROOT/tag
 if root.resolve()!=root or root.is_symlink():raise RuntimeError('Redirected review case')
 marker=root/'reservation.json'
 if marker.is_symlink()or not marker.is_file()or marker.stat().st_size>4096:raise RuntimeError('Missing review reservation')
 value=json.loads(marker.read_bytes())
 if value.get('packet')not in ('traverse-development-v1',REPOSITORY_PROFILE_PACKET) \
  or action and value.get('action')!=action:raise RuntimeError('Wrong review reservation')
 return root

def reserve_repository_profile():
 if d.ROOT.resolve()!=d.ROOT or not d.ROOT.is_dir():raise RuntimeError('Repository Preview profile root is unavailable')
 root=d.ROOT/str(uuid.uuid4()).upper()
 root.mkdir(mode=0o700)
 for name in ('state','cache'):(root/name).mkdir(mode=0o700)
 d.put(root/'reservation.json',dict(packet=REPOSITORY_PROFILE_PACKET,action='ordinary-release-review'))
 return root.name

def inventory(root: Path, *, maximum_bytes: int = MAX_PREVIEW_BUNDLE_BYTES) -> dict:
    if root.resolve() != root or root.is_symlink():
        raise RuntimeError('Redirected review app')
    result = {}
    total = 0
    for parent, children, files in os.walk(root, followlinks=False):
        for name in children + files:
            if len(result) >= 1024:
                raise RuntimeError('Local review artifact bound')
            path = Path(parent) / name
            facts = path.lstat()
            relative = str(path.relative_to(root))
            if facts.st_uid != os.getuid():
                raise RuntimeError('Unowned review artifact')
            if stat.S_ISLNK(facts.st_mode):
                if not path.resolve().is_relative_to(root):
                    raise RuntimeError('Review link escapes its bundle')
                result[relative] = dict(link=os.readlink(path))
            elif stat.S_ISREG(facts.st_mode):
                if facts.st_nlink != 1:
                    raise RuntimeError('Shared review executable or resource')
                if facts.st_mode & 0o6000:
                    raise RuntimeError('Privileged review executable/resource refused')
                total += facts.st_size
                if total > maximum_bytes:
                    raise RuntimeError('Local review artifact bound')
                result[relative] = dict(bytes=facts.st_size, sha256=d.digest(path), mode=stat.S_IMODE(facts.st_mode))
            elif stat.S_ISDIR(facts.st_mode):
                result[relative] = dict(directory=True, mode=stat.S_IMODE(facts.st_mode))
            else:
                raise RuntimeError('Unsupported review artifact type')
    return result

def main_symbol_inventory(bundle: Path) -> dict:
    from distribution import helper_symbols
    if bundle.name != 'Mac Explorer.app.dSYM':
        raise RuntimeError('Unexpected main-app symbol bundle')
    return inventory(bundle, maximum_bytes=helper_symbols.MAX_MAIN_APP_SYMBOL_BYTES)

def command(args):
 return subprocess.run(args,check=True,capture_output=True,timeout=30)

def native_symbols(source,configuration):
 """Check the compiler's symbols before allocating or signing a Preview."""
 from distribution import helper_symbols
 bundle=source.with_name(source.name+'.dSYM')
 if not bundle.exists():
  if configuration=='Release':raise RuntimeError('Release Preview requires its matching main-app symbols')
  return None
 binary=source/'Contents/MacOS/Mac Explorer'
 return bundle,helper_symbols.validate(binary,bundle),main_symbol_inventory(bundle)

def retain_native_symbols(app,root,checked):
 """Keep the exact main-app dSYM compressed beside an ordinary Preview."""
 from distribution import helper_symbols
 if checked is None:
  return dict(retained=False,scope='main executable only',reason='debug build did not produce a dSYM')
 bundle,proof,before=checked
 if before!=main_symbol_inventory(bundle):raise RuntimeError('Preview symbol source changed before retention')
 binary=app/'Contents/MacOS/Mac Explorer'
 if helper_symbols.uuids(binary)!=proof['UUIDs']:
  raise RuntimeError('Packaged Preview and main-app symbols differ')
 archive=root/'main-app-symbols.tar.gz'
 if archive.exists()or archive.is_symlink():raise RuntimeError('Preserve existing Preview symbols')
 with archive.open('xb')as stream:
  os.chmod(archive,0o600)
  with tarfile.open(fileobj=stream,mode='w:gz',compresslevel=6)as output:
   output.add(bundle,arcname=bundle.name,recursive=True)
 # Verify the compressed member bodies without another loose extraction.
 expected={bundle.name+'/'+name:item for name,item in before.items()}
 with tarfile.open(archive,'r:gz')as saved:
  members=saved.getmembers()
  if len({m.name for m in members})!=len(members)or set(m.name for m in members)!={bundle.name,*expected}:
   raise RuntimeError('Preview symbols archive names differ')
  for member in members:
   if member.name==bundle.name:
    if not member.isdir():raise RuntimeError('Preview symbols root differs')
    continue
   item=expected[member.name]
   if item.get('directory'):
    if not member.isdir():raise RuntimeError('Preview symbols directory differs')
   else:
    if not member.isfile()or member.size!=item['bytes']:raise RuntimeError('Preview symbols member differs')
    digest=hashlib.sha256()
    with saved.extractfile(member)as body:
     while chunk:=body.read(1<<20):digest.update(chunk)
    if digest.hexdigest()!=item['sha256']:raise RuntimeError('Preview symbols body differs')
 if before!=main_symbol_inventory(bundle)or helper_symbols.uuids(binary)!=proof['UUIDs']:
  raise RuntimeError('Preview symbol source changed')
 result=dict(retained=True,scope='main executable only',UUIDs=proof['UUIDs'],archive=archive.name,
  archiveSHA256=d.digest(archive),compressedBytes=archive.stat().st_size,files=before,hasCompileUnits=True)
 (root/'main-app-symbols.json').write_text(json.dumps(result,indent=2)+'\n')
 return {key:value for key,value in result.items()if key!='files'}

def seal_bundle(app,profile_case,build_reference,version,build,signer,team,storage,*,folder_opening=False,
                scanner_proof=None,scanner_previous=None,cloud_registrations=None):
 info_path = app / 'Contents/Info.plist'
 info = ordinary_preview_info(info_path)
 cloud_registrations=cloud_registrations or {}
 if not PREVIEW_CLOUD_CLIENT_KEYS.issuperset(cloud_registrations):raise ValueError('Unknown Preview connection')
 oauth_url_types=preview_oauth_url_types(cloud_registrations)
 if oauth_url_types and build_reference!='ordinary-release':
  raise RuntimeError('Native Preview sign-in requires an ordinary Release build')
 # Older ordinary projects may still copy a newly added directory guide.
 # Match the shipping generator's exclusions without changing the source app.
 from generate_project import source_membership_exceptions
 resources=app/'Contents/Resources'
 for name in sorted({Path(value).name for value in source_membership_exceptions()if value.endswith('.md')}):
  guide=resources/name
  if not guide.exists()and not guide.is_symlink():continue
  value=guide.lstat()
  if guide.resolve()!=guide or not stat.S_ISREG(value.st_mode)or value.st_uid!=os.getuid()or value.st_nlink!=1:
   raise RuntimeError('Redirected or shared engineering guide in staged Preview')
  guide.unlink()
 info.update(CFBundleIdentifier=IDENTIFIER,CFBundleName='Traverse Preview',CFBundleDisplayName='Traverse Preview',
  CFBundleShortVersionString=version,CFBundleVersion=build,MacExplorerDistributionChannel=CHANNEL,MacExplorerReviewCase=profile_case,MacExplorerReviewBuildCase=build_reference,
  MacExplorerReviewStorage='private-user-v1'if storage=='private-user'else'repository-v1')
 for key in list(info):
  if key in ['CFBundleDocumentTypes','CFBundleURLTypes','NSServices','MacExplorerPreviewFolderServices','MacExplorerPreviewFolderOpening','MacExplorerDevelopmentStateRoot','MacExplorerDevelopmentCacheRoot','MacExplorerStorageMode',SCANNER_INFO_KEY]or key.startswith('MacExplorerCopyPreview'):
   del info[key]
 if folder_opening:
  info['CFBundleDocumentTypes']=FOLDER_DOCUMENT_TYPES
  info['MacExplorerPreviewFolderOpening']='public-folder-v1'
  info['NSServices']=FOLDER_SERVICES
  info['MacExplorerPreviewFolderServices']='public-folders-service-v1'
 if oauth_url_types:
  info.update(cloud_registrations)
  info['CFBundleURLTypes']=oauth_url_types
 if scanner_proof is not None:info[SCANNER_INFO_KEY]=SCANNER_FORMAT
 info_path.write_bytes(plistlib.dumps(info,sort_keys=False))
 # Reuse the already selected development signer for normal local reviews.
 # Ad-hoc remains an explicit comparison, never an authentication fallback.
 # Every concrete nested code object is sealed before the enclosing app.
 for p in sorted((app/'Contents/MacOS').glob('*.dylib')):
  command(['codesign','--force','--sign',signer,'--timestamp=none',str(p)])
 scanner_reused=False
 for name,identifier in ROLE_IDS.items():
  p=app/'Contents/Helpers'/name
  if not p.is_file()or p.is_symlink():raise RuntimeError('Review helper missing')
  if name=='storage-scanner-worker'and scanner_proof is not None:
   scanner_reused=seal_scanner(app,signer,team,scanner_proof,scanner_previous,profile_case,version,build)
  else:
   command(['codesign','--force','--sign',signer,'--timestamp=none','--identifier',identifier,str(p)])
 # Reuse the composition owner; Preview keeps its exact v1 manifest and rights.
 from build_drive_health_worker import embed as embed_drive_health
 embed_drive_health(app,preview=(signer,team,profile_case))
 for name in ['SMBHelperManifest.plist','SFTPHelperManifest.plist']:
  p=app/'Contents/Resources'/name;value=plistlib.loads(p.read_bytes())
  if value.get('version')!=1 or value.get('channel')!='development'or value.get('parentIdentifier')!='local.macexplorer.development':
   raise RuntimeError('Unexpected original local helper policy')
  value['parentIdentifier']=IDENTIFIER;value['teamIdentifier']=team
  for role,entry in value['roles'].items():
   leaf={'browser':'smb-browser-worker','resolver':'smb-resolver-worker','sftp':'sftp-metadata-worker'}.get(role)
   if leaf is None or entry.get('identifier')!=ROLE_IDS[leaf]:raise RuntimeError('Unexpected helper role')
   entry['sha256']=d.digest(app/'Contents/Helpers'/leaf)
  p.write_bytes(plistlib.dumps(value,sort_keys=False))
 command(['codesign','--force','--sign',signer,'--timestamp=none','--identifier',IDENTIFIER,str(app)])
 command(['codesign','--verify','--strict','--deep',str(app)])
 return scanner_reused

def package_native(configuration,version,build,profile_case,repository_profile=False,*,google_client_id=None,onedrive_client_id=None,dropbox_app_key=None,pcloud_client_key=None):
 """Use the ordinary incremental product, without another project/source graph."""
 import dev
 if configuration not in ['Debug','Release']or not version or not build.isdecimal():
  raise ValueError('An explicit native configuration/version/build is required')
 registrations={key:value for key,value in [(PREVIEW_GOOGLE_CLIENT_KEY,google_client_id),
  (PREVIEW_ONEDRIVE_CLIENT_KEY,onedrive_client_id),
  (PREVIEW_DROPBOX_APP_KEY,dropbox_app_key),
  (PREVIEW_PCLOUD_CLIENT_KEY,pcloud_client_key)] if value is not None}
 if registrations:
  preview_oauth_url_types(registrations)
  if configuration!='Release':raise ValueError('Native Preview sign-in requires an ordinary Release build')
 if str(uuid.UUID(profile_case)).upper()!=profile_case:raise ValueError('Canonical existing profile required')
 if repository_profile:
  checked_case(profile_case,'ordinary-release-review')
  storage='repository'
 else:
  installed=Path('/Applications/Traverse Preview.app')
  command(['codesign','--verify','--strict','--deep',str(installed)])
  current=plistlib.loads((installed/'Contents/Info.plist').read_bytes())
  if current.get('CFBundleIdentifier')!=IDENTIFIER or current.get('MacExplorerReviewCase')!=profile_case \
      or current.get('MacExplorerDistributionChannel')!=CHANNEL:
   raise RuntimeError('Use the signed installed Preview profile; no migration or new private namespace')
  storage='private-user'if current.get('MacExplorerReviewStorage')=='private-user-v1'else'repository'
 if storage not in ['repository','private-user']:raise RuntimeError('Unknown existing profile storage')
 source=dev.BUILD/('xcode'if configuration=='Debug'else'xcode-release')/'Build/Products'/configuration/'Mac Explorer.app'
 command(['codesign','--verify','--strict','--deep',str(source)])
 ordinary_preview_info(source/'Contents/Info.plist')
 before=inventory(source);sources=d.native_sources()
 scanner_proof=scanner.embedded_provenance(source/'Contents/Helpers/storage-scanner-worker',current=True)
 if scanner_proof is None:
  raise RuntimeError('Current scanner provenance required before native packaging')
 executable=source/'Contents/MacOS/Mac Explorer'
 if max((d.REPO/name).stat().st_mtime_ns for name in sources)>executable.stat().st_mtime_ns:
  raise RuntimeError('Build the current native source before packaging')
 checked_symbols=native_symbols(source,configuration)
 # The already-approved development identity is reused, never selected by fallback.
 signer='3FAFAC05E68A576A7D23B1DF71A939955375ECAD';team='CDLNJRG82U'
 scanner_previous=scanner_donor(installed,scanner_proof,profile_case,scanner_signing_input(signer,team)) \
  if not repository_profile else None
 root=dev.local_directory('previews/'+version+'-'+build)
 app=root/'Traverse Preview.app'
 if app.exists()or app.is_symlink():raise RuntimeError('Preserve the existing Preview artifact; choose a new build number')
 (root/'inputs.json').write_text(json.dumps(dict(configuration=configuration,version=version,build=build,
  packagerSHA256=d.digest(Path(__file__)),
  sourceInventory=before,sourceSHA256=sources,profileCase=profile_case,storage=storage),indent=2)+'\n')
 shutil.copytree(source,app,symlinks=True)
 scanner_reused=seal_bundle(app,profile_case,'ordinary-'+configuration.lower(),version,build,signer,team,storage,
  folder_opening=True,scanner_proof=scanner_proof,scanner_previous=scanner_previous,cloud_registrations=registrations)
 after=inventory(app)
 symbols=retain_native_symbols(app,root,checked_symbols)
 if before!=inventory(source)or sources!=d.native_sources():raise RuntimeError('Current source/product changed during packaging')
 if scanner.embedded_provenance(source/'Contents/Helpers/storage-scanner-worker',current=True)!=scanner_proof:
  raise RuntimeError('Ordinary scanner provenance changed during packaging')
 if scanner_previous is not None:
  if scanner_donor(installed,scanner_proof,profile_case,scanner_signing_input(signer,team))!=scanner_previous:
   raise RuntimeError('Installed scanner donor changed during packaging')
 fields=ordinary_preview_info(app/'Contents/Info.plist',allowing_native_connections=bool(registrations))
 if not preview_associations_valid(fields,folder_opening=True)or fields.get('NSServices')!=FOLDER_SERVICES \
  or fields.get('MacExplorerPreviewFolderServices')!='public-folders-service-v1' \
  or {key:fields[key] for key in PREVIEW_CLOUD_CLIENT_KEYS if key in fields}!=registrations:
  raise RuntimeError('Unexpected Preview folder, Service or callback metadata')
 result=dict(passed=True,app=str(app),version=version,build=build,configuration=configuration,
  profileCase=profile_case,storage=storage,team=team,inventory=after,sourceUnchanged=True,
  publicReleaseActions=0,sandboxed=False,folderOpening=True,folderServices=True,mainAppSymbols=symbols,
  nativeGoogleDriveSignIn=google_client_id is not None,
  nativeOneDriveSignIn=onedrive_client_id is not None,
  nativeDropboxSignIn=dropbox_app_key is not None,
  nativePCloudSignIn=pcloud_client_key is not None,
  scannerProvenance=scanner_proof is not None,scannerSignedBytesReused=scanner_reused)
 (root/'result.json').write_text(json.dumps(result,indent=2)+'\n')
 print(json.dumps({k:result[k]for k in ['passed','app','version','build','profileCase','sandboxed']}),flush=True)
 return root

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--native-configuration', choices=['Debug', 'Release'], required=True)
    parser.add_argument('--version', required=True)
    parser.add_argument('--build-number', required=True)
    profiles = parser.add_mutually_exclusive_group(required=True)
    profiles.add_argument('--profile-case')
    profiles.add_argument('--new-repository-profile', action='store_true',
        help='Start a separate local profile for this ordinary Preview without borrowing an older test case.')
    parser.add_argument('--repository-profile', action='store_true',
        help='Use an owned repository-local review case in place of the installed profile.')
    parser.add_argument('--google-preview-client-file', type=Path,
        help='Opt in to native Google Drive sign-in with a file containing only the public macOS client ID.')
    parser.add_argument('--onedrive-preview-client-file', type=Path,
        help='Opt in to native OneDrive sign-in with a file containing only the public Microsoft application ID.')
    parser.add_argument('--dropbox-preview-app-key-file', type=Path,
        help='Opt in to native Dropbox sign-in with a file containing only the public Dropbox app key.')
    parser.add_argument('--pcloud-preview-client-file', type=Path,
        help='Opt in to native pCloud API sign-in with a file containing only the public pCloud client key.')
    args = parser.parse_args()
    if args.new_repository_profile and args.repository_profile:
        parser.error('--repository-profile selects an existing case; use only --new-repository-profile for a new case')
    if args.new_repository_profile and args.native_configuration != 'Release':
        parser.error('New repository Preview profiles require an ordinary Release build')
    google_client_id = read(args.google_preview_client_file.absolute(), 256).decode('ascii').strip() \
        if args.google_preview_client_file is not None else None
    onedrive_client_id = read(args.onedrive_preview_client_file.absolute(), 256).decode('ascii').strip() \
        if args.onedrive_preview_client_file is not None else None
    dropbox_app_key = read(args.dropbox_preview_app_key_file.absolute(), 256).decode('ascii').strip() \
        if args.dropbox_preview_app_key_file is not None else None
    pcloud_client_key = read(args.pcloud_preview_client_file.absolute(), 256).decode('ascii').strip() \
        if args.pcloud_preview_client_file is not None else None
    if google_client_id is not None:
        google_preview_url_types(google_client_id)
    if onedrive_client_id is not None:
        onedrive_preview_url_types(onedrive_client_id)
    if dropbox_app_key is not None:
        dropbox_preview_url_types(dropbox_app_key)
    if pcloud_client_key is not None:
        pcloud_preview_url_types(pcloud_client_key)
    profile_case = reserve_repository_profile() if args.new_repository_profile else args.profile_case
    package_native(args.native_configuration, args.version, args.build_number,
                   profile_case, args.repository_profile or args.new_repository_profile,
                   google_client_id=google_client_id, onedrive_client_id=onedrive_client_id,
                   dropbox_app_key=dropbox_app_key, pcloud_client_key=pcloud_client_key)


if __name__ == '__main__':
    main()
