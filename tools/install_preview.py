"""Exclusive publication and synchronization for the local Preview refresh."""
from __future__ import annotations
import ctypes,os,plistlib,stat,sys
from pathlib import Path
sys.dont_write_bytecode=True
import preview as p
d=p.d
DESTINATION=Path('/Applications/Traverse Preview.app')

def pinned_parent(path):
 if not path.is_absolute()or path.resolve()!=path or path.is_symlink():raise RuntimeError('Redirected install parent')
 fd=os.open(path,os.O_RDONLY|os.O_DIRECTORY|os.O_CLOEXEC|0x20000000)
 value=os.fstat(fd)
 if not stat.S_ISDIR(value.st_mode)or value.st_uid not in [0,os.getuid()]or value.st_mode&0o002:
  os.close(fd);raise RuntimeError('Untrusted install parent')
 return fd,value

def fresh_parent(fd,path,before):
 value=path.lstat();held=os.fstat(fd)
 if path.resolve()!=path or (value.st_dev,value.st_ino,value.st_mode,value.st_uid)!=(before.st_dev,before.st_ino,before.st_mode,before.st_uid) \
  or (held.st_dev,held.st_ino)!=(value.st_dev,value.st_ino):raise RuntimeError('Install parent changed')

def publish_exclusive(parent,source,destination):
 if any(not leaf or leaf in ['.','..']or '/'in leaf or '\0'in leaf for leaf in [source,destination])or source==destination:
  raise RuntimeError('Invalid publication leaf')
 rename=ctypes.CDLL('/usr/lib/libSystem.B.dylib',use_errno=True).renameatx_np
 rename.argtypes=[ctypes.c_int,ctypes.c_char_p,ctypes.c_int,ctypes.c_char_p,ctypes.c_uint];rename.restype=ctypes.c_int
 # The selected SDK's sys/stdio.h declares RENAME_EXCL=0x00000004.
 if rename(parent,os.fsencode(source),parent,os.fsencode(destination),4)!=0:
  code=ctypes.get_errno();raise OSError(code,os.strerror(code))

def production_snapshot():
 app=Path('/Applications/Traverse.app')
 if not app.exists():return dict(present=False)
 if app.resolve()!=app or app.is_symlink():raise RuntimeError('Production app redirection refused')
 value=app.lstat();info=app/'Contents/Info.plist';fields=plistlib.loads(info.read_bytes());executable=fields.get('CFBundleExecutable')
 if not isinstance(executable,str)or '/'in executable or executable in ['', '.', '..']:raise RuntimeError('Unexpected production executable')
 return dict(present=True,device=value.st_dev,inode=value.st_ino,infoSHA256=d.digest(info),
  executableSHA256=d.digest(app/'Contents/MacOS'/executable),identifier=fields.get('CFBundleIdentifier'),
  version=fields.get('CFBundleShortVersionString'),build=fields.get('CFBundleVersion'))

def flush_stage(app,inventory):
 for name,item in inventory.items():
  if 'sha256'not in item:continue
  fd=os.open(app/name,os.O_RDONLY|os.O_CLOEXEC|0x20000000)
  try:
   before=os.fstat(fd)
   if not stat.S_ISREG(before.st_mode)or before.st_uid!=os.getuid()or before.st_nlink!=1 or before.st_size!=item['bytes']:
    raise RuntimeError('Staged file changed before synchronization')
   os.fsync(fd);after=os.fstat(fd)
   if(before.st_dev,before.st_ino,before.st_size,before.st_mtime_ns,before.st_ctime_ns)!=(after.st_dev,after.st_ino,after.st_size,after.st_mtime_ns,after.st_ctime_ns):
    raise RuntimeError('Staged file changed during synchronization')
  finally:os.close(fd)
 # Persist each new namespace before publishing the bundle's root. File fsync
 # alone does not commit the directory entries that name those files.
 directories=[app/name for name,item in inventory.items()if item.get('directory')]+[app]
 for path in sorted(directories,key=lambda value:len(value.parts),reverse=True):
  if path.resolve()!=path or path.is_symlink():raise RuntimeError('Staged directory was redirected')
  fd=os.open(path,os.O_RDONLY|os.O_DIRECTORY|os.O_CLOEXEC|0x20000000)
  try:
   before=os.fstat(fd)
   if not stat.S_ISDIR(before.st_mode)or before.st_uid!=os.getuid():raise RuntimeError('Unowned staged directory')
   os.fsync(fd);after=os.fstat(fd);named=path.lstat()
   identity=lambda value:(value.st_dev,value.st_ino,value.st_mode,value.st_uid)
   if identity(before)!=identity(after)or identity(before)!=identity(named):raise RuntimeError('Staged directory changed during synchronization')
  finally:os.close(fd)
