"""Host-side native feature checks, separate from the ordinary app compiler.

The ordinary dev CLI loads this module only for native-check. It reuses the
same App checks, generated fixtures, product proof and operation owners.
Signed qualification roles can also pin this controller in their input map.
"""
from __future__ import annotations

import ctypes
from dataclasses import dataclass
import bz2
import gzip
import lzma
import hashlib
import io
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import struct
import subprocess
import tarfile
import time
import uuid
import zipfile
import zlib
from urllib.parse import unquote, urlsplit

from dev import (
    APP, BUILD, HEADLESS_EDITOR_CASES, NATIVE_OPERATION_CASES, ROOT, build, compiled_debug_inputs, environment, local_directory,
    product_inputs, read_artifact, require_unlocked_console,
)

def generated_quarantine(path: Path) -> bytes:
    """Read one generated regular file's bounded raw mark through public Darwin fd APIs."""
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        facts = os.fstat(descriptor)
        if not stat.S_ISREG(facts.st_mode) or facts.st_nlink != 1 or facts.st_uid != os.geteuid():
            raise RuntimeError("Generated quarantine source is not an owned regular file")
        native = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        call = native.fgetxattr
        call.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t,
                         ctypes.c_uint32, ctypes.c_int]
        call.restype = ctypes.c_ssize_t
        count = call(descriptor, b"com.apple.quarantine", None, 0, 0, 0)
        if not 1 <= count <= 4096:
            raise RuntimeError("Generated quarantine mark is absent or outside its read bound")
        data = ctypes.create_string_buffer(count)
        if call(descriptor, b"com.apple.quarantine", data, count, 0, 0) != count:
            raise RuntimeError("Generated quarantine mark changed during its read")
        return data.raw[:count]
    finally:
        os.close(descriptor)


def verify_native_archive_creation(case: Path, feature: str, *, marked_source_create: bool, tar_format: str = "tar") -> Path:
    """Finish independent archive checks without launching another App process."""
    if feature not in ("create-zip", "create-tar"):
        raise ValueError("Only generated archive creation can use this verification")
    evidence = case / "evidence"
    report = json.loads((evidence / "native.json").read_bytes())
    expected_format = tar_format if feature == "create-tar" else "zip"
    if report.get("passed") is not True or report.get("format") != expected_format:
        raise RuntimeError("Native archive creation receipt is missing or unsuccessful")
    if marked_source_create:
        if report.get("markedSource") is not True or report.get("coldUndoSucceeded") is not True \
                or report.get("sourceMarkUnchanged") is not True or report.get("outputRemoved") is not True:
            raise RuntimeError("Marked archive cold Undo did not preserve the generated source")
        warm = json.loads((evidence / "marked-create.json").read_bytes())
        output_name = warm.get("outputName")
        if warm.get("passed") is not True or warm.get("format") != expected_format \
                or warm.get("coldUndoPending") is not True or not isinstance(output_name, str) \
                or not output_name or "/" in output_name or output_name in (".", "..") \
                or not output_name.endswith("." + expected_format) \
                or (case / "source/Input" / output_name).exists():
            raise RuntimeError("Marked archive warm Create receipt or cold output state changed")
        source_mark = generated_quarantine(case / "source/Input/Root.txt")
        if hashlib.sha256(source_mark).hexdigest() != warm.get("sourceQuarantineSHA256"):
            raise RuntimeError("Independent generated source mark check failed after cold Undo")
    source_report = json.loads((evidence / "source.json").read_bytes())
    if feature == "create-tar":
        mode = {"tar": "r:", "tar.gz": "r:gz", "tar.bz2": "r:bz2", "tar.xz": "r:xz"}[expected_format]
        with tarfile.open(evidence / ("Created." + expected_format), mode=mode) as archive:
            members = archive.getmembers()
            if len(members) != source_report["files"] + source_report["folders"] or any(
                    not (member.isfile() or member.isdir()) for member in members):
                raise RuntimeError("Independent TAR namespace/type check failed")
            names = [member.name.rstrip("/") for member in members]
            if len(set(names)) != len(names) or dict(zip(names,
                    ("directory" if member.isdir() else "file" for member in members))) != source_report["members"]:
                raise RuntimeError("Independent TAR exact namespace/duplicate check failed")
            actual = {member.name: hashlib.sha256(archive.extractfile(member).read()).hexdigest()
                      for member in members if member.isfile()}
    else:
        with zipfile.ZipFile(evidence / "Created.zip") as archive:
            if archive.testzip() is not None:
                raise RuntimeError("Independent ZIP creation CRC check failed")
            actual = {member.filename: hashlib.sha256(archive.read(member)).hexdigest()
                      for member in archive.infolist() if not member.is_dir()}
    if actual != source_report["hashes"]:
        raise RuntimeError("Independent archive payload comparison failed")
    result = {"passed": True, "format": expected_format, "files": len(actual), "allBodiesExact": True}
    receipt = evidence / "independent-creation.json"
    if receipt.exists():
        if json.loads(receipt.read_bytes()) != result:
            raise RuntimeError("Existing independent archive receipt differs from current verification")
    else:
        with receipt.open("x") as output:
            json.dump(result, output); output.write("\n")
    return receipt


def verify_stopped_marked_archive_creation(case: Path) -> Path:
    """Resume only the independent final check of an exact generated two-process case."""
    base = BUILD / "traverse-development"
    if case.parent != base or case.resolve() != case or str(uuid.UUID(case.name)).upper() != case.name:
        raise ValueError("Resume requires an exact generated archive creation case")
    facts = case.lstat()
    if not stat.S_ISDIR(facts.st_mode) or facts.st_uid != os.geteuid() or facts.st_mode & 0o077:
        raise ValueError("Resume case is not an owned private directory")
    marker = json.loads((case / "reservation.json").read_bytes())
    if marker.get("packet") != "traverse-development-v1" or marker.get("action") != "archive-creation" \
            or marker.get("markedSourceCreate") is not True or marker.get("format") not in ("zip", "tar", "tar.xz"):
        raise ValueError("Resume case has no marked archive creation reservation")
    compiled = json.loads((case / "evidence/compiled-inputs.json").read_bytes())
    if compiled.get("format") != "traverse-native-build-v1" or compiled.get("passed") is not True \
            or compiled.get("configuration") != "Debug" or compiled.get("application") != str(APP) \
            or not isinstance(compiled.get("productSHA256"), dict) or not compiled["productSHA256"]:
        raise RuntimeError("The stopped case has no compiled ordinary App receipt")
    feature = "create-zip" if marker["format"] == "zip" else "create-tar"
    return verify_native_archive_creation(case, feature, marked_source_create=True, tar_format=marker["format"])


def _write_generated_archive(path: Path, bodies: dict[str, bytes], format: str) -> None:
    if format == "zip":
        with zipfile.ZipFile(path, "x", compression=zipfile.ZIP_DEFLATED) as target:
            for name, body in bodies.items():
                target.writestr(name, body)
    else:
        mode = {"tar": "w", "tar.gz": "w:gz", "tar.bz2": "w:bz2", "tar.xz": "w:xz"}[format]
        with tarfile.open(path, mode, format=tarfile.USTAR_FORMAT) as target:
            for name, body in bodies.items():
                member = tarfile.TarInfo(name)
                member.mode = 0o755 if name.endswith("/") else 0o644
                member.size = len(body)
                member.type = tarfile.DIRTYPE if name.endswith("/") else tarfile.REGTYPE
                target.addfile(member, io.BytesIO(body))


def _generated_path_absent(path: Path) -> bool:
    try:
        path.lstat()
    except FileNotFoundError:
        return True
    return False


@dataclass(frozen=True)
class _FinderRecoveryArea:
    record_id: str
    device: int
    inode: int
    mode: int


def _finder_recovery_areas(journal: Path, records: dict[str, tuple[int, Path]], parents: set[Path],
                           *, state: str = "committed") -> dict[Path, _FinderRecoveryArea]:
    """Recognize exact generated journal areas, never an arbitrary hidden prefix."""
    if state not in ("committed", "undone") or not 1 <= len(records) <= 6 \
            or any(str(uuid.UUID(key)).upper() != key or version not in (16, 17)
                   or destination.parent not in parents for key, (version, destination) in records.items()) \
            or journal.resolve() != journal or not journal.is_relative_to(BUILD) \
            or any(parent.resolve() != parent or not parent.is_relative_to(BUILD) for parent in parents):
        raise RuntimeError("Generated recovery selection differs")
    original = read_artifact(journal, 16 << 20)
    journal_facts, parent_facts = journal.lstat(), journal.parent.lstat()
    if journal_facts.st_uid != os.getuid() or stat.S_IMODE(journal_facts.st_mode) != 0o600 \
            or parent_facts.st_uid != os.getuid() or not stat.S_ISDIR(parent_facts.st_mode) \
            or stat.S_IMODE(parent_facts.st_mode) != 0o700:
        raise RuntimeError("Generated journal is not private and owned")
    wal = journal.with_name(journal.name + "-wal")
    if wal.is_symlink() or wal.exists() and wal.stat().st_size:
        raise RuntimeError("Active journal prevents independent recovery read")
    connection = sqlite3.connect(journal.as_uri() + "?mode=ro&immutable=1", uri=True)
    try:
        rows = connection.execute("SELECT id,state,head,checksum FROM jobs").fetchall()
        areas = connection.execute("SELECT job,ordinal,payload,checksum FROM areas").fetchall()
        steps = connection.execute("SELECT job,ordinal,payload,checksum FROM steps").fetchall()
        if {row[0] for row in rows} != set(records) or len(rows) != len(records) \
                or len(areas) != len(records) or {row[0] for row in areas} != set(records) \
                or len(steps) != len(records) or {row[0] for row in steps} != set(records):
            raise RuntimeError("Generated recovery record set differs")
        for ident, actual_state, payload, checksum in rows:
            if len(payload) > 1 << 20 or hashlib.sha256(payload).hexdigest() != checksum:
                raise RuntimeError("Generated recovery head checksum differs")
            head = json.loads(payload)
            if actual_state != state or head.get("state") != state or head.get("id") != ident \
                    or head.get("operation") != "Extract TAR" or head.get("version") != records[ident][0]:
                raise RuntimeError("Generated recovery record contract differs")
        result = {}
        for ident, ordinal, payload, checksum in areas:
            if ordinal != 0 or len(payload) > 1 << 20 or hashlib.sha256(payload).hexdigest() != checksum:
                raise RuntimeError("Generated recovery area checksum differs")
            area = json.loads(payload)
            url = urlsplit(area["url"])
            decoded = unquote(url.path, errors="strict")
            path = Path(decoded)
            if url.scheme != "file" or url.netloc or url.query or url.fragment \
                    or decoded != str(path) + "/" or path.parent not in parents \
                    or not re.fullmatch(r"\.mac-explorer-recovery-[0-9A-F-]{36}", path.name) \
                    or str(uuid.UUID(path.name.removeprefix(".mac-explorer-recovery-"))).upper() \
                        != path.name.removeprefix(".mac-explorer-recovery-") \
                    or path.resolve() != path or path in result:
                raise RuntimeError("Generated recovery area path differs")
            facts = path.lstat()
            witness = area["identity"]
            if not stat.S_ISDIR(facts.st_mode) or facts.st_uid != os.getuid() \
                    or stat.S_IMODE(facts.st_mode) != 0o700 \
                    or facts.st_dev != path.parent.lstat().st_dev \
                    or (facts.st_dev, facts.st_ino, facts.st_mode) != \
                        (witness["device"], witness["inode"], witness["mode"]):
                raise RuntimeError("Generated recovery area identity differs")
            marker = path / ".mac-explorer-recovery-v1"
            expected = ("MacExplorer recovery v1\n" + ident + "\nRetained until explicit cleanup.\n").encode()
            if read_artifact(marker, 128) != expected or stat.S_IMODE(marker.lstat().st_mode) != 0o600 \
                    or marker.lstat().st_uid != os.getuid():
                raise RuntimeError("Generated recovery marker differs")
            expected_names = {marker.name} if state == "committed" else {marker.name, "payload"}
            if {item.name for item in path.iterdir()} != expected_names:
                raise RuntimeError("Generated recovery area contents differ")
            if state == "undone":
                retained = (path / "payload").lstat()
                if retained.st_uid != os.getuid() or not (
                        stat.S_ISREG(retained.st_mode) and retained.st_nlink == 1 if records[ident][0] == 17
                        else stat.S_ISDIR(retained.st_mode)):
                    raise RuntimeError("Generated retained payload kind differs")
            after = path.lstat()
            if (after.st_dev, after.st_ino, after.st_mode) != (facts.st_dev, facts.st_ino, facts.st_mode):
                raise RuntimeError("Generated recovery area changed during observation")
            result[path] = _FinderRecoveryArea(ident, facts.st_dev, facts.st_ino, facts.st_mode)
        for ident, ordinal, payload, checksum in steps:
            if ordinal != 0 or len(payload) > 1 << 20 or hashlib.sha256(payload).hexdigest() != checksum:
                raise RuntimeError("Generated recovery step checksum differs")
            step = json.loads(payload)
            area = next(path for path, witness in result.items() if witness.record_id == ident)
            for field, expected in (("source", area / "payload"), ("destination", records[ident][1])):
                url = urlsplit(step[field])
                decoded = unquote(url.path, errors="strict")
                if url.scheme != "file" or url.netloc or url.query or url.fragment \
                        or decoded not in (str(expected), str(expected) + "/"):
                    raise RuntimeError("Generated recovery step path differs")
            if step.get("undone") is not (state == "undone"):
                raise RuntimeError("Generated recovery step state differs")
    finally:
        connection.close()
    if read_artifact(journal, 16 << 20) != original:
        raise RuntimeError("Generated recovery journal changed during observation")
    return result


def _finder_payload_names(parent: Path, *, recovery_areas: dict[Path, _FinderRecoveryArea] | None = None) -> set[str]:
    """Finder may save its view state; no other extra output is ignored."""
    names = {item.name for item in parent.iterdir()}
    if '.DS_Store' in names:
        facts = (parent / '.DS_Store').lstat()
        if not stat.S_ISREG(facts.st_mode) or facts.st_uid != os.getuid() \
                or facts.st_nlink != 1 or facts.st_mode & 0o111 or facts.st_size > 64 << 10:
            raise RuntimeError('Generated Finder metadata differs')
    retained = {path.name for path in (recovery_areas or {}) if path.parent == parent}
    if not retained <= names:
        raise RuntimeError("Expected generated recovery area is missing")
    for path, witness in (recovery_areas or {}).items():
        if path.parent == parent:
            facts = path.lstat()
            if (facts.st_dev, facts.st_ino, facts.st_mode) != (witness.device, witness.inode, witness.mode):
                raise RuntimeError("Generated recovery area changed before namespace inspection")
    return names - {'.DS_Store'} - retained


def _run_generated_finder_promise(command: list[str], case: Path, env: dict[str, str], output,
                                  *, archive: bool = False, destination: Path | None = None,
                                  archive_kinds: tuple[str, ...] = ("file", "folder"),
                                  archive_routes: tuple[tuple[str, str, Path], ...] | None = None,
                                  archive_journal: Path | None = None,
                                  on_launch=None, audit=None, signal_on_uncertainty: bool = True) -> subprocess.CompletedProcess:
    """One ordinary owner, an independent receiver and bounded native controls."""
    destination = destination or case / "source/Destination"
    routes = archive_routes if archive_routes is not None else tuple(
        (kind, kind, destination) for kind in (archive_kinds if archive else ("file",)))
    if not 1 <= len(routes) <= 6 or len({route[0] for route in routes}) != len(routes) \
            or archive_routes is not None and (not archive or archive_journal is None):
        raise ValueError("Generated receiver routes differ")
    for route, kind, parent in routes:
        if not route or kind not in ("file", "folder") or parent.is_symlink() or not parent.is_dir() \
                or parent.resolve() != parent or not parent.is_relative_to(case / "source"):
            raise ValueError("Generated receiver destination differs")
    process = subprocess.Popen(command, cwd=ROOT, env=env, stdin=subprocess.PIPE,
                               stdout=output, stderr=subprocess.STDOUT)
    offset, pending, opened, phase, phase_kind = 0, b"", set(), None, None
    began, settled = time.monotonic(), None
    delivered, sent, failures, events = [], [], [], []
    delivered_records = {}
    cancelling, controls = False, 0
    last_audit = began
    def send(message: bytes, *, close: bool) -> None:
        nonlocal controls
        if controls >= len(routes):
            raise RuntimeError("Generated receiver control count exceeded")
        if process.stdin is None or process.stdin.closed:
            raise RuntimeError("Generated receiver control pipe closed")
        process.stdin.write(message)
        process.stdin.flush()
        controls += 1
        if close:
            process.stdin.close()
    try:
        if on_launch is not None:
            on_launch(process.pid)
        while True:
            if audit is not None and time.monotonic() - last_audit >= 1:
                audit()
                last_audit = time.monotonic()
            output.flush()
            data = Path(output.name).read_bytes()
            if len(data) > 2 << 20:
                raise RuntimeError("Generated receiver output exceeded its bound")
            pending += data[offset:]
            offset = len(data)
            while b"\n" in pending:
                line, pending = pending.split(b"\n", 1)
                if not line.startswith(b"TRAVERSE_PROMISE "):
                    continue
                event = json.loads(line[len(b"TRAVERSE_PROMISE "):])
                events.append(event)
                kind, values = event.get("event"), event.get("values", {})
                if kind == "failed":
                    failures.append(values)
                    if not cancelling and process.poll() is None and len(sent) < len(routes):
                        send(b"cancel\n", close=True)
                        cancelling = True
                if kind == "ready" and not cancelling:
                    phase_kind = values.get("kind", "file")
                    phase = values.get("route") if archive_routes is not None else phase_kind
                    if len(sent) >= len(routes) or (phase, phase_kind) != routes[len(sent)][:2] \
                            or phase in delivered:
                        raise RuntimeError("Generated receiver phase differs")
                    destination = routes[len(sent)][2]
                    if destination not in opened:
                        if (_finder_payload_names(destination) if archive_routes is not None
                                else next(destination.iterdir(), None)):
                            raise RuntimeError("Generated Finder destination was not empty")
                        subprocess.run(["/usr/bin/open", "-b", "com.apple.finder", str(destination)],
                                       check=True, capture_output=True, timeout=15)
                        opened.add(destination)
                    print(f"Generated {phase} drag ready: {destination}", flush=True)
                if kind == "write-completed" and not cancelling:
                    if phase is None or values.get("nativeCallback") is not True \
                            or values.get("parentChoices") != (0 if archive else 1) or phase in delivered \
                            or archive_routes is not None and values.get("route") != phase:
                        raise RuntimeError("Generated external callback or parent choice differs")
                    delivered.append(phase)
                    if archive_routes is not None:
                        ident = values.get("recordID")
                        if not isinstance(ident, str) or str(uuid.UUID(ident)).upper() != ident \
                                or ident in delivered_records:
                            raise RuntimeError("Generated delivery record differs")
                        delivered_records[ident] = (17 if phase_kind == "file" else 16,
                            destination / ("Generated Promise.txt" if phase_kind == "file" else "Generated Folder"))
                    settled = time.monotonic()
            if not cancelling and phase in delivered and phase not in sent and settled is not None and time.monotonic() - settled >= 0.75:
                expected = {"Generated Promise.txt": b"Generated first root\n" if archive else b"Traverse generated promise control\n"}
                if phase_kind == "folder":
                    expected = {"Generated Folder/Report.txt": b"Generated folder member\n",
                                "Generated Folder/Deep/More.txt": b"Generated nested member\n"}
                    empty = destination / "Generated Folder/Empty"
                    if empty.is_symlink() or not empty.is_dir() or next(empty.iterdir(), None) is not None:
                        raise RuntimeError("Generated empty folder differs")
                for name, body in expected.items():
                    if read_artifact(destination / name, len(body)) != body:
                        raise RuntimeError("Generated Finder output differs")
                if archive_routes is not None:
                    expected_leaves = {"Generated Promise.txt" if kind == "file" else "Generated Folder"
                        for route, kind, parent in routes if route in delivered and parent == destination}
                    areas = _finder_recovery_areas(archive_journal, delivered_records,
                        {parent for _, _, parent in routes})
                    if _finder_payload_names(destination, recovery_areas=areas) != expected_leaves:
                        raise RuntimeError("Generated Finder destination has an extra output")
                sent.append(phase)
                send(b"finish\n", close=len(sent) == len(routes))
            if process.poll() is not None:
                break
            if time.monotonic() - began > (600 if archive else 300):
                raise RuntimeError("Generated Finder gesture deadline; success not inferred")
            time.sleep(0.1)
        wanted = [route for route, _, _ in routes]
        receiver = {"passed": not failures and delivered == sent == wanted,
                    "nativeFailures": failures, "independentDeliveries": delivered,
                    "controlMessages": controls, "finishedInputs": sent, "additionalParentChoices": 0 if archive else 1,
                    "events": events}
        receiver_path = case / "evidence/finder-receiver.json"
        descriptor = os.open(receiver_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(descriptor, "w") as receipt:
            receipt.write(json.dumps(receiver, indent=2) + "\n")
        return subprocess.CompletedProcess(command, process.returncode)
    finally:
        if process.stdin is not None and not process.stdin.closed:
            process.stdin.close()
        if process.poll() is None:
            if not signal_on_uncertainty:
                # EOF asks the existing native owner to cancel and drain. A
                # signed acceptance never turns an uncertain close into a kill.
                process.wait(timeout=30)
            else:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)


def write_gpt_gap_fixture(path: Path, sector: int = 512, middle_mib: int = 80) -> None:
    """Create a sparse disposable image with leading and middle gaps of different sizes."""
    if sector not in (512, 4096):
        raise ValueError("Unexpected GPT fixture sector size")
    sectors_per_mib = (1 << 20) // sector
    table_sectors = 16_384 // sector
    last = (224 + middle_mib) * sectors_per_mib - 1
    regions = ((80, 96), (96 + middle_mib, 160 + middle_mib))
    table = bytearray(128 * 128)
    kind = uuid.UUID("0fc63daf-8483-4772-8e79-3d69d8477de4")
    for index, (start, end) in enumerate(regions):
        part = uuid.uuid5(uuid.NAMESPACE_OID, f"Traverse generated partition {index}")
        struct.pack_into("<16s16sQQQ", table, 128 * index, kind.bytes_le, part.bytes_le,
                         start * sectors_per_mib, end * sectors_per_mib - 1, 0)
    protective = bytearray(sector)
    struct.pack_into("<BBBBBBBBII", protective, 446, 0, 0, 2, 0, 0xee, 255, 255, 255, 1, last)
    protective[510:512] = b"\x55\xaa"
    disk = uuid.uuid5(uuid.NAMESPACE_OID, "Traverse generated GPT gap fixture")
    with path.open("xb") as output:
        path.chmod(0o600)
        output.truncate((last + 1) * sector)
        output.write(protective)
        for here, other, at in ((1, last, 2), (last, 1, last - table_sectors)):
            header = bytearray(sector)
            struct.pack_into("<8sIIIIQQQQ16sQIII", header, 0, b"EFI PART", 0x10000, 92, 0, 0, here, other,
                             2 + table_sectors, last - table_sectors - 1, disk.bytes_le, at, 128, 128, zlib.crc32(table))
            struct.pack_into("<I", header, 16, zlib.crc32(header[:92]))
            output.seek(here * sector)
            output.write(header)
            output.seek(at * sector)
            output.write(table)
        for start, _ in regions:
            output.seek(start * (1 << 20) + 8_192)
            output.write(b"Traverse generated allocated extent\n")


def write_vhdx_metadata_fixture(path: Path, variant: str) -> None:
    """Write a small detached image with two independently checksummed copies."""
    mib = 1 << 20
    capacity = 8 * mib
    metadata_offset = 3 * mib
    disk_id = uuid.UUID("46a53284-e4c9-4058-a7ec-dd385aaf108e")

    def seal(data: bytearray) -> bytearray:
        crc = 0xffffffff
        for byte in data:
            crc ^= byte
            for _ in range(8):
                crc = (crc >> 1) ^ (0x82f63b78 if crc & 1 else 0)
        struct.pack_into("<I", data, 4, crc ^ 0xffffffff)
        return data

    def header(sequence: int, pending: bool) -> bytearray:
        data = bytearray(4096)
        struct.pack_into("<4sIQ", data, 0, b"head", 0, sequence)
        data[16:32] = uuid.UUID("e4969aa8-56b0-474d-9488-bc5a4e6d8f76").bytes_le
        data[32:48] = disk_id.bytes_le
        if pending:
            data[48:64] = uuid.UUID("8efde417-f288-459a-8c5a-1ce100088c79").bytes_le
        struct.pack_into("<HHIQ", data, 64, 0, 1, mib, mib)
        return seal(data)

    def regions(metadata: int) -> bytearray:
        data = bytearray(64 << 10)
        struct.pack_into("<4sIII", data, 0, b"regi", 0, 2, 0)
        for index, (identifier, offset) in enumerate((
            ("2dc27766-f623-4200-9d64-115e9bfd4a08", 2 * mib),
            ("8b7ca206-4790-4b9a-b8fe-575f050f886e", metadata),
        )):
            struct.pack_into("<16sQII", data, 16 + 32 * index, uuid.UUID(identifier).bytes_le, offset, mib, 1)
        return seal(data)

    fixed = variant in ("fixed", "conversion-fixed")
    metadata = bytearray(64 << 10)
    struct.pack_into("<8sHH", metadata, 0, b"metadata", 0, 5)
    values = bytearray()
    for index, (identifier, flags, body) in enumerate((
        ("caa16737-fa36-4d43-b3b6-33f0aa44e76b", 4, struct.pack("<II", mib, int(fixed))),
        ("2fa54224-cd1b-4876-b211-5dbed83bf4b8", 6, struct.pack("<Q", capacity)),
        ("beca12ab-b2e6-4523-93ef-c309e000c746", 6, disk_id.bytes_le),
        ("8141bf1d-a96f-4709-ba47-f233a8faab5f", 6, struct.pack("<I", 512)),
        ("cda348c7-445d-4471-9cc9-e9885251c556", 6, struct.pack("<I", 4096)),
    )):
        struct.pack_into("<16sIIII", metadata, 32 + 32 * index, uuid.UUID(identifier).bytes_le,
                         len(metadata) + len(values), len(body), flags, 0)
        values.extend(body)
    first, second = header(1, False), header(2, variant == "pending")
    table, duplicate = regions(metadata_offset), regions(4 * mib if variant == "conflict" else metadata_offset)
    if variant == "degraded":
        first[4] ^= 1
        table[4] ^= 1
    if fixed:
        blocks = [block * mib | 6 for block in range(4, 12)]
    elif variant in ("dynamic", "aliased"):
        # The same virtual data as the fixed image, with reordered extents,
        # an explicit zero block, and canonical unallocated entries.
        blocks = [5 * mib | 6, 0, 2, 4 * mib | 6, 0, 0, 6 * mib | 6, 0]
        if variant == "aliased":
            blocks[3] = blocks[0]
    else:
        blocks = []
    with path.open("xb") as stream:
        path.chmod(0o600)
        stream.truncate(12 * mib if fixed else 7 * mib if blocks else 5 * mib)
        for offset, data in ((0, b"vhdxfile"), (64 << 10, first), (128 << 10, second),
                             (192 << 10, table), (256 << 10, duplicate), (metadata_offset, metadata + values)):
            stream.seek(offset)
            stream.write(data)
        if blocks:
            stream.seek(2 * mib)
            stream.write(struct.pack("<8Q", *blocks))
        if variant in ("dynamic", "conversion-fixed"):
            for index in (0, 3, 6):
                stream.seek((blocks[index] & ~(mib - 1)) + 8_192)
                stream.write(f"Traverse generated VHDX virtual block {index}\n".encode())


def write_apfs_recovery_fixture(path: Path) -> str:
    """Make a small erased locator with a synthetic descriptor and volume map."""
    block = 4096
    data = bytearray(256 * block)
    transaction = 10

    def seal(contents):
        a = b = 0
        modulus = 0xffffffff
        for (word,) in struct.iter_unpack("<I", contents[8:]):
            a += word
            b += a
        low = modulus - (a + b) % modulus
        high = modulus - (a + low) % modulus
        struct.pack_into("<II", contents, 0, low, high)
        return contents

    def record(object_id, kind, subtype=0):
        contents = bytearray(block)
        struct.pack_into("<QQII", contents, 8, object_id, transaction, kind, subtype)
        return contents

    def store(index, contents):
        data[index * block:(index + 1) * block] = seal(contents)

    header = record(1, 0x80000001)
    struct.pack_into("<4sIQQQQ", header, 32, b"NXSB", block, len(data) // block, 0, 0, 2)
    header[72] = 5
    struct.pack_into("<IIQQIIIIII", header, 104, 4, 4, 1, 16, 2, 2, 0, 2, 0, 2)
    struct.pack_into("<QQQIIQ", header, 152, 1100, 8, 1101, 0, 1, 1026)
    store(2, header)

    descriptor = record(1, 0x4000000c)
    struct.pack_into("<II", descriptor, 32, 1, 2)
    for index, kind in enumerate((0x80000005, 0x80000011)):
        struct.pack_into("<IIIIQQQ", descriptor, 40 + index * 40, kind, 0, block, 0, 0, 1100 + index, 16 + index)
        store(16 + index, record(1100 + index, kind))
    store(1, descriptor)

    omap = record(8, 0x4000000b)
    struct.pack_into("<I", omap, 40, 0x40000002)
    struct.pack_into("<Q", omap, 48, 9)
    store(8, omap)
    leaf = record(9, 0x40000002, 11)
    end = block - 40
    struct.pack_into("<HHIHHHH", leaf, 32, 7, 0, 1, 0, 4, 16, end - 16 - 76)
    struct.pack_into("<HHQQ", leaf, 56, 0, 16, 1026, transaction)
    struct.pack_into("<IIQ", leaf, end - 16, 0, block, 11)
    struct.pack_into("<IIIIIIQQ", leaf, end, 0x12, block, 16, 16, 16, 16, 1, 1)
    store(9, leaf)
    volume = record(1026, 13)
    volume[32:36] = b"APSB"
    volume[240] = 7
    struct.pack_into("<Q", volume, 264, 1)
    volume[704:723] = b"Generated APFS Data"
    store(11, volume)

    with path.open("xb") as output:
        path.chmod(0o600)
        output.write(data)
    header[128:152] = bytes(24)
    data[:block] = seal(header)
    return hashlib.sha256(data).hexdigest()


def native_check(feature: str, *, skip_build: bool, interactive: bool, motion: bool, large_interface: bool = False,
                 motion_mode: str = "full", offscreen: bool = False, typing_only: bool = False,
                 editor_case: str | tuple[str, ...] | None = None,
                 operation_case: str | None = None,
                 generated_port: int | None = None, private_input: bytes | None = None,
                 generated_fingerprint: str | None = None,
                 generated_flow: str = "uploads", sample_health: bool = False, random_benchmark: int | None = None,
                 quick_mix_benchmark: bool = False, all_workloads_benchmark: bool = False,
                 promise_flow: bool = False, folder_flow: bool = False, external_promise_receiver: bool = False,
                 public_tree: bool = False, public_archive: bool = False,
                 incremental_analysis: bool = False, connection_phase: str = "persistence",
                 marked_source_create: bool = False, archive_format: str = "zip") -> Path:
    """Run existing feature checks in the ordinary app, with generated data only."""
    if typing_only and feature != "editor-lines":
        raise ValueError("Typing-only coverage requires editor-lines")
    editor_cases = (editor_case,) if isinstance(editor_case, str) else editor_case or ()
    if editor_cases and (feature != "editor-lines" or typing_only or len(set(editor_cases)) != len(editor_cases)
                         or any(re.fullmatch(r"[a-zA-Z0-9-]{1,110}", case) is None for case in editor_cases)):
        raise ValueError("Focused editor cases must be distinct exact names for editor-lines without --typing-only")
    if feature == "editor-lines" and offscreen and not (editor_cases and HEADLESS_EDITOR_CASES.issuperset(editor_cases)):
        raise ValueError("Native editor-line checks require a foreground window")
    if operation_case is not None and (feature != "operation-access"
                                       or operation_case not in NATIVE_OPERATION_CASES):
        raise ValueError("Select a supported operation-access journey")
    foreground_operation = operation_case in ("folder-comparison-editor", "disk-image-move-vhd-partition",
                                               "synced-drive-pane-copy", "icloud-drive-pane-copy", "koofr-original-save",
                                               "koofr-folder-original-save", "koofr-file-rename", "koofr-pane-copy", "pcloud-group-upload")
    if foreground_operation and offscreen and operation_case not in ("koofr-original-save", "koofr-folder-original-save"):
        raise ValueError("This operation check requires its foreground fixture window")
    offscreen = offscreen or operation_case is not None and not foreground_operation
    if feature == "storage-chart-integration" and offscreen:
        raise ValueError("Chart integration requires its visible native Properties and analysis windows")
    if feature == "external-tools" and (not interactive or offscreen):
        raise ValueError("External-tools requires --interactive: opens Terminal and FileMerge on generated fixtures")
    if feature == "selection-group" and motion and motion_mode != "full":
        raise ValueError("Rename motion recording uses Full motion")
    xz_tar = archive_format == "tar.xz" and feature == "compressed-tar" and not public_archive
    xz_create = archive_format == "tar.xz" and feature == "create-tar" and not public_archive
    xz_tar_editor = archive_format == "tar.xz" and feature == "tar-editor" and not (interactive or public_archive)
    tar_export = feature == "archive-export" and (
        archive_format in ("tar", "tar.gz", "tar.bz2")
        or archive_format == "tar.xz" and not (external_promise_receiver or public_archive))
    if archive_format != "zip" and not (xz_tar or tar_export or xz_create or xz_tar_editor):
        raise ValueError("Select the archive format supported by this generated check")
    gzip_tar = feature == "create-targz"
    bzip2_tar = feature == "create-tarbz2"
    if gzip_tar or bzip2_tar:
        if marked_source_create:
            raise ValueError("gzip TAR has a separate development creation route")
        feature = "create-tar"
    gzip_tar_editor = feature == "tar-gzip-editor"
    bzip2_tar_editor = feature == "tar-bzip2-editor"
    tar_editor = feature in ("tar-editor", "tar-gzip-editor", "tar-bzip2-editor")
    marked_archive_editor = tar_editor and marked_source_create
    if marked_archive_editor:
        marked_source_create = False
    native_zip_recovery = feature == "zip-editor-native-recovery"
    native_zip_update = feature in ("zip-update-native", "zip-editor-native", "zip-editor-native-recovery")
    if feature in ("zip-editor-native", "zip-editor-native-recovery", "tar-editor", "tar-gzip-editor", "tar-bzip2-editor"):
        feature = "editor-preferences"
    if not offscreen:
        require_unlocked_console()
    if connection_phase not in ("address", "find", "selection", "persistence", "completion", "escape", "viewport", "pin-readiness", "storage-space") \
            or feature != "connection-metadata" and connection_phase != "persistence":
        raise ValueError("Choose a connection phase only for connection-metadata")
    if incremental_analysis and (feature != "analysis-persistence" or
                                 any((interactive, motion, large_interface))):
        raise ValueError("Incremental analysis uses the existing two-process standard persistence flow")
    if feature == "analysis-persistence" and offscreen and any((interactive, motion, large_interface)):
        raise ValueError("Offscreen analysis is functional only, without motion, visual sizing or interaction")
    largest_generated = feature in ("largest-direct-folders", "largest-expanded")
    if largest_generated and not offscreen:
        raise ValueError("The focused Largest Files and Folders checks use the generated offscreen flow")
    benchmark_modes = sum(map(bool, (random_benchmark, quick_mix_benchmark, all_workloads_benchmark)))
    if sample_health and feature != "drive-status" or benchmark_modes and feature != "drive-benchmark" or benchmark_modes > 1:
        raise ValueError("Choose the matching drive flow for hardware sampling or one benchmark mode")
    if folder_flow:
        promise_flow = True
        if feature == "archive-export" and not external_promise_receiver:
            raise ValueError("Archive folder-flow selects the actual Finder gesture")
    if external_promise_receiver:
        promise_flow = True
        if feature not in ("sftp-batch-download", "archive-export") or folder_flow and feature != "archive-export" or any((offscreen, motion, large_interface, interactive,
                                                     generated_port is not None, generated_fingerprint is not None,
                                                     private_input is not None)):
            raise ValueError("The generated external receiver uses the visible SFTP or archive Finder flow")
    if public_archive and feature not in ("tar-archive", "compressed-tar"):
        raise ValueError("Public TAR candidates reuse the existing plain/compressed TAR flow")
    if marked_source_create and (feature not in ("create-zip", "create-tar") or not offscreen
                                 or any((interactive, motion, large_interface))):
        raise ValueError("Marked archive creation uses only the generated offscreen ZIP/TAR flow")
    if public_tree and not (feature == "archive-pane" or feature == "sftp-batch-download" and folder_flow):
        raise ValueError("The public-tree candidate reuses archive-pane or the SFTP folder flow")
    if promise_flow and (feature not in ("sftp-batch-download", "archive-export") or motion or large_interface or offscreen):
        raise ValueError("Promise callbacks use the existing visible SFTP receive flow without motion/layout variants")
    if feature == "sftp-connected-actions":
        if generated_port is None or not 1024 < generated_port < 65536 \
                or generated_fingerprint is None or re.fullmatch(r"SHA256:[A-Za-z0-9+/]{43}", generated_fingerprint) is None \
                or private_input is not None or generated_flow not in ("uploads", "remote-moves", "remote-cut") \
                or any((offscreen, interactive, motion, large_interface, promise_flow, folder_flow)):
            raise ValueError("The scoped generated SFTP listener and exact public host fingerprint are required")
    elif generated_fingerprint is not None:
        raise ValueError("A generated host fingerprint applies only to sftp-connected-actions")
    elif feature == "smb-connected-uploads":
        if generated_flow not in ("uploads", "uploads-folders", "uploads-new-items", "file-actions", "directory-actions", "file-actions-move", "file-actions-cut", "file-actions-copy", "editor-original", "download-drops", "download-drops-gestures", "download-drops-folder"):
            raise ValueError("Unknown generated SMB flow")
        if generated_port is None or not 1024 < generated_port < 65536 or private_input is None \
                or len(private_input) != 129 or private_input[-1:] != b"\n" \
                or any(value not in b"0123456789abcdef" for value in private_input[:-1]):
            raise ValueError("The scoped generated SMB listener and private stdin secret are required")
        # The existing native reader expects hexadecimal-encoded UTF-8, not
        # the generated password's already-hexadecimal text itself.
        decoded = bytes.fromhex(private_input[:-1].decode("ascii"))
        if len(decoded) != 64 or any(value not in b"0123456789abcdef" for value in decoded):
            raise ValueError("The exact generated SMB password encoding is required")
    elif generated_port is not None or private_input is not None or generated_flow != "uploads":
        raise ValueError("Private SMB inputs apply only to the consolidated Upload flow")
    specifications = {
        "sidebar-layout": ("native-sidebar-layout", "--check-sidebar-layout", "sidebar-layout-result.json"),
        "local-editor": ("editor-native-application", "--check-local-editor", "native-editor-app.json"),
        "operation-access": ("operation-access-recovery", "--check-operation-access", "result.json"),
        "archive-pane": ("traverse-archive-pane-destination", "--check-archive-pane-destination", "result.json"),
        "archive-export": ("native-archive-export", "--check-archive-promise-export", "native-archive-promise-export.json"),
        "trash-command": ("trash-app-route-generated", "--check-trash-app-route-generated", "result.json"),
        "remote-properties": ("remote-item-properties", "--check-remote-properties", "native-remote-properties.json"),
        "support-details": ("support-details", "--check-support-details", "native.json"),
        "external-tools": ("external-tools", "--check-external-tools", "native.json"),
        "transfer-diagnostics": ("transfer-diagnostics", "--check-transfer-diagnostics", "native-transfer-diagnostics.json"),
        "clipboard-admission": ("clipboard-admission-diagnostics", "--check-clipboard-diagnostics", "native-clipboard-diagnostics.json"),
        "connection-fields": ("native-connection-fields", "--check-connection-fields", "native-connection-fields.json"),
        "editor-preferences": ("native-editor-preferences", "--check-editor-preferences", "native-editor-preferences.json"),
        "editor-comparison": ("native-editor-preferences", "--check-editor-preferences", "native-editor-preferences.json"),
        "drive-benchmark": ("native-drive-benchmark", "--check-drive-benchmark-native", "native-drive-benchmark.json"),
        "drive-status": ("native-drive-storage-status", "--check-drive-storage-status", "native-storage-status.json"),
        "startup-analysis": ("native-properties-capacity", "--check-properties-capacity", "properties-capacity.json"),
        "editor-lines": ("native-editor-line-commands", "--check-editor-line-commands", "editor-line-commands.json"),
        "tar-archive": ("plain-tar-native", "--check-tar-archive", "native-tar-archive.json"),
        "compressed-tar": ("plain-tar-native", "--check-tar-archive", "native-tar-archive.json"),
        "create-zip": ("archive-creation", "--check-zip-creation", "native.json"),
        "create-tar": ("archive-creation", "--check-zip-creation", "native.json"),
        "batch-rename": ("batch-rename", "--check-batch-rename", "native.json"),
        "selection-group": ("selection-group-native", "--check-selection-group-native",
                            "native-selection-group.json" if motion else "native-selection-group-recover.json"),
        "zip-update-add": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-update-rename": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-update-tracked": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-update-native": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-update-new-folder": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-update-duplicate": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-update-move": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-update-copy": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-new-folder-copy": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-update-folder": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-update-remove": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-update-empty": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-add-copy": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-rename-copy": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-rename-folder-copy": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-remove-copy": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "zip-remove-folder-copy": ("native-zip-rename-copy", "--check-zip-rename-copy", "native-zip-rename-copy.json"),
        "analysis-persistence": ("native-analysis-persistence", "--check-analysis-persistence", "persistence-repair-result.json"),
        "largest-direct-folders": ("native-largest-direct-folders", "--check-largest-files-ui", "result.json"),
        "largest-expanded": ("native-largest-expanded", "--check-largest-files-ui", "result.json"),
        "settings-motion": ("settings-sidebar-v1", "--check-settings-sidebar", "native-settings-sidebar.json"),
        "help-motion": ("help-form-motion-v1", "--check-help-motion", "native-help-motion.json"),
        "tool-windows": ("motion-audit", "--check-development-motion", "native.json"),
        "window-lifecycle": ("motion-audit", "--check-development-motion", "native.json"),
        "pane-motion": ("motion-audit", "--check-development-motion", "native.json"),
        "appearance-motion": ("motion-audit", "--check-development-motion", "native.json"),
        "sidebar-motion": ("motion-audit", "--check-development-motion", "native.json"),
        "storage-chart": ("motion-audit", "--check-development-motion", "native.json"),
        "storage-chart-integration": ("native-storage-chart-integration", "--check-chart-integration", "native.json"),
        "server-prompts": ("motion-audit", "--check-development-motion", "native.json"),
        "sftp-profiles": ("motion-audit", "--check-development-motion", "native.json"),
        "folder-default": ("folder-default-app-composition", "--check-folder-default-composition", "native-folder-default.json"),
        "hover-summary": ("hover-summary-readability", "--check-summary-hover", "native-hover-summary.json"),
        "connection-metadata": ("connection-navigation-v1", "--check-connection-navigation", "native-connection-navigation.json"),
        "sftp-batch-download": ("native-sftp-download-batch", "--check-sftp-download-ui", "native-download-batch.json"),
        "sftp-group-upload": ("native-sftp-drop-upload", "--check-sftp-drop-upload", "native-sftp-drop-upload.json"),
        "smb-transfer-menus": ("smb-selected-download-ordinary-native", "--check-smb-selected-download", "native-smb-download.json"),
        "connect-model": ("native-smb-connect-model", "--check-smb-connect-standalone", "connect.json"),
        "smb-connected-uploads": ("native-smb-connected-uploads", "--check-smb-connect-live", "connect-live-uploads.json"),
        "sftp-connected-actions": ("sftp-native-auth-transfer", "--check-sftp-auth-transfer", "native-auth-transfer.json"),
    }
    if not skip_build:
        build()
    action, flag, report = specifications[feature]
    archive_kinds = ("folder",) if folder_flow else ("file", "folder")
    if feature == "archive-export" and external_promise_receiver:
        action, flag, report = "native-archive-export-finder", "--check-archive-promise-gesture", "native-archive-promise-cold.json"
    if feature == "smb-connected-uploads":
        report = f"connect-live-{generated_flow}.json"
    elif folder_flow and feature != "archive-export":
        report = "native-sftp-folder-drop.json"
    elif external_promise_receiver and feature != "archive-export":
        report = "native-sftp-external-promise.json"
    elif promise_flow and feature != "archive-export":
        report = "native-sftp-promise.json"
    elif incremental_analysis:
        report = "persistence-unchanged-reopen-result.json"
    controller_inputs = {name: hashlib.sha256(read_artifact(ROOT / name, 1 << 20)).hexdigest()
                         for name in ("tools/dev.py", "tools/native_checks.py")}
    compiled_bytes, compiled = compiled_debug_inputs(require_current_source=marked_source_create or largest_generated)
    case = local_directory("traverse-development/" + str(uuid.uuid4()).upper())
    case.chmod(0o700)
    # The older sealed Trash adapter owns capitalized State; avoid a second
    # spelling on the default case-insensitive macOS filesystem.
    directories = ("source", "cache", "evidence") if feature == "trash-command" else ("source", "state", "cache", "evidence")
    for name in directories:
        (case / name).mkdir(mode=0o700)
    marker = {"packet": "traverse-development-v1",
              "action": "native-sftp-promise-gesture" if external_promise_receiver and feature != "archive-export" else action}
    if external_promise_receiver:
        marker["externalPromiseReceiver"] = True
    if feature == "editor-comparison":
        marker["editorComparisonOnly"] = True
    if operation_case:
        marker["operationCase"] = operation_case
    if marked_source_create:
        marker.update(markedSourceCreate=True, format="tar.xz" if xz_create else "tar" if feature == "create-tar" else "zip")
    if sample_health:
        if feature != "drive-status":
            raise ValueError("Hardware sampling applies only to the existing drive-status flow")
        marker["healthSamplesMaximum"] = 5
    (case / "reservation.json").write_text(json.dumps(marker) + "\n")
    # Preserve the compact compiled snapshot, not another product/source copy.
    # Independent source work may continue while this immutable app is checked.
    (case / "evidence/compiled-inputs.json").write_bytes(compiled_bytes)
    (case / "evidence/controller-inputs.json").write_text(json.dumps(controller_inputs, sort_keys=True) + "\n")
    if feature in ("appearance-motion", "sidebar-motion"):
        folder = case / "source/Appearance"
        folder.mkdir(mode=0o700)
        (folder / "Sample folder").mkdir(mode=0o700)
        (folder / "Sample file.txt").write_bytes(b"Traverse appearance review\n")
    if feature == "drive-status" and offscreen:
        for variant in ("fixed", "degraded", "pending", "conflict"):
            write_vhdx_metadata_fixture(case / f"source/Generated {variant} VHDX.vhdx", variant)
    archive_export_source, finder_destination = None, None
    if feature == "archive-export":
        if external_promise_receiver:
            bodies = {"Archive/Generated Promise.txt": b"Generated first root\n",
                      "Archive/Generated Folder/Report.txt": b"Generated folder member\n",
                      "Archive/Generated Folder/Deep/More.txt": b"Generated nested member\n",
                      "Archive/Generated Folder/Empty/": b""}
            (case / "source/Source").mkdir(mode=0o700)
            destination_name = "Finder Destination " + case.name[:8]
            finder_destination = case / "source" / destination_name
            finder_destination.mkdir(mode=0o700)
            archive_export_source = case / "source/Source" / ("Generated." + archive_format)
        else:
            bodies = {"First.txt": b"Generated first root\n", "Last.txt": b"Generated last root\n",
                      "Folder/Member.txt": b"Generated folder member\n", "Folder/Empty/": b""}
            archive_export_source = case / "source" / ("Generated." + archive_format)
            destination_name = "Destination"
        _write_generated_archive(archive_export_source, bodies, archive_format)
        (case / "inputs.json").write_text(json.dumps(dict(archiveFormat=archive_format, publicPublication=True,
            kind="folder" if folder_flow else "both", directAccess=True, destinationName=destination_name,
            sourceSHA256=hashlib.sha256(archive_export_source.read_bytes()).hexdigest())) + "\n")
    if feature == "selection-group":
        if large_interface:
            mode = "full-light150" if motion else "off-light150"
        else:
            mode = "off-light150" if motion_mode == "off" else motion_mode + "-dark"
        selection_group_phases = ("rename-motion",) if motion else ("suite", "recover")
        items = case / "source/Items"
        for name in ("Folder", "Empty", "Taken", "Away"):
            (items / name).mkdir(mode=0o700, parents=True)
        for name, body in {"Alpha.txt": b"generated alpha", "Folder/Child.txt": b"generated child",
                           "Stale.txt": b"generated stale", "Restart.txt": b"generated restart"}.items():
            (items / name).write_bytes(body)
            (items / name).chmod(0o600)
        for phase in selection_group_phases:
            (case / f"selection-group-admission-{phase}.json").write_text(json.dumps(dict(
                format="ordinary-selection-group-review-v1", case=case.name, mode=mode, phase=phase)) + "\n")
    if feature == "trash-command":
        # Reuse the existing sealed rename adapter and actual Browser command;
        # this regression makes no macOS Trash call and needs no copied App.
        (case / "reservation.json").chmod(0o600)
        for name in ("Input", "Returned", "State"):
            (case / name).mkdir(mode=0o700)
        fixture = case / "Input/Generated.bin"
        fixture.write_bytes(b"Traverse generated App Trash route v1\n")
        fixture.chmod(0o600)
    if feature == "operation-access":
        (case / "source/Destination").mkdir(mode=0o700)
        (case / "source/Generated.txt").write_bytes(b"Generated access UI fixture.\n")
        four_kib_fat = operation_case == "disk-image-add-fat32-4kn"
        four_kib_efi = operation_case == "disk-image-add-efi-4kn"
        four_kib_gap = four_kib_fat or four_kib_efi or operation_case in ("disk-image-add-4kn", "disk-image-add-exfat-4kn", "disk-image-add-apfs-4kn")
        if four_kib_gap or operation_case == "disk-image-add-gap":
            write_gpt_gap_fixture(case / "source/Original.img", sector=4096 if four_kib_gap else 512,
                                  middle_mib=320 if four_kib_efi else 264 if four_kib_fat else 80)
        if operation_case == "disk-image-rebuild-apfs":
            marker["apfsRecoveredSHA256"] = write_apfs_recovery_fixture(case / "source/Original.apfs")
        if operation_case == "disk-image-convert-vhdx":
            for variant in ("dynamic", "conversion-fixed", "aliased"):
                write_vhdx_metadata_fixture(case / f"source/Generated {variant}.vhdx", variant)
        with zipfile.ZipFile(case / "source/Access.zip", mode="x", compression=zipfile.ZIP_DEFLATED) as archive:
            archive.writestr("Received.txt", b"Generated cold Undo access.\n")
        marker["archiveSHA256"] = hashlib.sha256((case / "source/Access.zip").read_bytes()).hexdigest()
        (case / "reservation.json").write_text(json.dumps(marker) + "\n")
    if feature == "archive-pane":
        for name in ("Source", "Destination/Existing", "Alternative"):
            (case / "source" / name).mkdir(mode=0o700, parents=True)
        payloads = {"Selected/Keep.txt": b"Generated pane extraction\n" * 16,
                    "Selected/Deep/Nested.txt": b"Generated selected child\n" * 13,
                    "Unselected.txt": b"Generated unselected payload\n" * 11}
        with zipfile.ZipFile(case / "source/Source/Generated.zip", mode="x", compression=zipfile.ZIP_DEFLATED) as archive:
            for name, body in payloads.items():
                archive.writestr(name, body)
        (case / "source/Source/Copy.txt").write_bytes(b"Generated existing pane Copy regression\n")
        (case / "source/Destination/Existing/Keep.txt").write_bytes(b"Generated existing destination sentinel\n")
        expected = {name: hashlib.sha256(body).hexdigest() for name, body in payloads.items()}
        (case / "oracle.json").write_text(json.dumps(dict(whole=expected,
            selected={name: digest for name, digest in expected.items() if name.startswith("Selected/")})) + "\n")
    upload_bodies = {"First.txt": b"Generated first file", "Last.txt": b"Generated last file",
                     "Folder/Member.txt": b"Generated folder member"}
    if feature == "transfer-diagnostics":
        (case / "source/Source").mkdir(mode=0o700)
        (case / "source/Destination").mkdir(mode=0o700)
        (case / "source/Source/Generated-private-file.txt").write_bytes(b"Generated private diagnostic body.\n")
    if feature == "clipboard-admission":
        source = case / "source/PRIVATE-SOURCE"
        source.mkdir(mode=0o700)
        (source / "PRIVATE-CLIPBOARD.txt").write_bytes(b"Generated clipboard acceptance only.\n")
        (source / "PRIVATE-CLIPBOARD.txt").chmod(0o600)
        (case / "source/Destination").mkdir(mode=0o700)
        (case / "source/Denied").mkdir(mode=0o500)
        (case / "source/Blocker").write_bytes(b"Generated non-directory.\n")
    if feature == "storage-chart-integration":
        steam = case / "source/Steam"
        for name in ("", "steamapps", "steamapps/common", "steamapps/common/Game", "steamapps/workshop"):
            (steam / name).mkdir(mode=0o700)
        for name, body in (("steamapps/common/Game/game.dat", b"G" * 30),
                           ("steamapps/workshop/item.bin", b"W" * 40)):
            with (steam / name).open("xb") as output:
                output.write(body)
            (steam / name).chmod(0o600)
    if feature == "sftp-group-upload":
        local = case / "source/Local"
        (local / "Folder").mkdir(mode=0o700, parents=True)
        for name, body in upload_bodies.items():
            (local / name).write_bytes(body)
    if feature == "sftp-connected-actions":
        local = case / "source/Local"
        local.mkdir(mode=0o700)
        (local / "Upload.bin").write_bytes(b"Traverse generated permission continuation.\n")
    if feature == "smb-connected-uploads" and generated_flow not in ("uploads-new-items", "file-actions-copy", "editor-original"):
        local = case / "source/Local"
        for name in ("Generated Folder/Empty", "Generated Folder/Nested", "Mixed Folder"):
            (local / name).mkdir(mode=0o700, parents=True)
        files = {"Final.bin": bytes(range(128)), "Verified.bin": bytes(index % 251 for index in range(32769)),
                 "Existing.bin": b"Generated collision input.\n", "Mixed.txt": b"Generated mixed upload.\n",
                 "Generated Folder/Note.txt": b"Generated folder note.\n",
                 "Generated Folder/Nested/Member.bin": bytes((index + 7) % 251 for index in range(32785)),
                 "Mixed Folder/Member.txt": b"Generated mixed folder.\n"}
        for name, data in files.items():
            (local / name).write_bytes(data); (local / name).chmod(0o600)
    if feature == "local-editor":
        # Legacy fixture-kind token consumed by the existing verifier, not a
        # copied source graph or an additional authorization/retention packet.
        (case / "editor-app-admission.json").write_text(json.dumps({"master": "46F68181-FA2B-4308-8713-7D518F2FF08C"}) + "\n")
    if feature in ("settings-motion", "help-motion"):
        marker = "settings-admission.json" if feature == "settings-motion" else "help-motion-admission.json"
        (case / marker).write_text(json.dumps({"master": "46F68181-FA2B-4308-8713-7D518F2FF08C", "mode": motion_mode}) + "\n")
    if feature in ("tool-windows", "window-lifecycle"):
        (case / "source/Upload.txt").write_bytes(b"Generated upload review only.\n")
    if feature == "folder-default":
        (case / "folder-default-composition-admission.json").write_text(json.dumps({
            "master": "46F68181-FA2B-4308-8713-7D518F2FF08C", "liveHandlerQueries": 0,
            "liveAssociationSetters": 0, "fakeBackendOnly": True,
            "captureProfile": "folder-default-static-dark-v1"}) + "\n")
    if feature == "hover-summary":
        folder = case / "source/steamapps"
        folder.mkdir(mode=0o700)
        for name in ("One.txt", "Two.txt"):
            with (folder / name).open("xb") as output:
                output.write(b"Generated folder summary fixture.\n.")
    if feature == "largest-direct-folders":
        source = case / "source"
        (source / "Archive/Movies").mkdir(mode=0o700, parents=True)
        (source / "Build").mkdir(mode=0o700)
        for name, size in (("Archive/Top.bin", 8_192), ("Archive/Movies/Clip.bin", 131_072),
                           ("Archive/Movies/Zero.bin", 0), ("Build/Artifact.out", 65_536), ("Readme.txt", 1_024)):
            path = source / name
            with path.open("xb") as output:
                output.write(b"F" * size)
            path.chmod(0o600)
        os.link(source / "Archive/Movies/Clip.bin", source / "Archive/Movies/Alias.bin")
    if feature == "largest-expanded":
        folder = case / "source/Archive"
        (folder / "Nested").mkdir(mode=0o700, parents=True)
        for number in range(1, 133):
            with (folder / f"Generated {number:03}.txt").open("xb") as output:
                output.write(b"A" * number)
        with (folder / "Nested/Generated outside.txt").open("xb") as output:
            output.write(b"B" * 512)
        reserved = case / "source" / (".traverse-copy-storage-" + case.name)
        reserved.mkdir(mode=0o700)
        with (reserved / "Generated private stage.txt").open("xb") as output:
            output.truncate(1 << 20)
        legacy = case / "source" / (".mac-explorer-recovery-" + case.name)
        legacy.mkdir(mode=0o700)
        with (legacy / "Generated retained stage.txt").open("xb") as output:
            output.truncate(1 << 20)
    if feature == "connection-metadata":
        (case / "source/GeneratedMetadataOnly.txt").write_bytes(b"Generated metadata only.\n")
        (case / "packet-admission.json").write_text(json.dumps({
            "master": "46F68181-FA2B-4308-8713-7D518F2FF08C", "phase": connection_phase}) + "\n")
    if feature == "batch-rename":
        parent = case / "source/Items"
        parent.mkdir(mode=0o700)
        for name, body in (("One.txt", b"one\n"), ("Two.txt", b"two\n"), ("Three.json", b"{}\n")):
            (parent / name).write_bytes(body)
        with zipfile.ZipFile(case / "source/Batch Rename.zip", mode="x", compression=zipfile.ZIP_DEFLATED) as archive:
            for name, body in (("Folder/", b""), ("Folder/Empty/", b""), ("Folder/Child.txt", b"child\n"),
                               ("Top.txt", b"top\n"), ("Occupied/Keep.txt", b"keep\n")):
                archive.writestr(name, body)
    if feature in ("create-zip", "create-tar"):
        from verify_zip_creation import fixture as creation_fixture
        creation_fixture(case, False)
        if feature == "create-tar":
            source = case / "source/Input"
            (source / "Folder/Stream 01.bin").rename(source / "Folder" / ("日本語-" + "λ" * 60 + ".bin"))
            report_path = case / "evidence/source.json"
            source_report = json.loads(report_path.read_bytes())
            source_report["hashes"] = {str(path.relative_to(source)): hashlib.sha256(path.read_bytes()).hexdigest()
                                       for path in source.rglob("*") if path.is_file()}
            report_path.write_text(json.dumps(source_report) + "\n")
        report_path = case / "evidence/source.json"
        source_report = json.loads(report_path.read_bytes())
        source_report["members"] = {str(path.relative_to(case / "source/Input")):
                                    "directory" if path.is_dir() else "file"
                                    for path in (case / "source/Input").rglob("*")}
        report_path.write_text(json.dumps(source_report) + "\n")
    if feature in ("tar-archive", "compressed-tar"):
        # A tiny independent PNG without external assets. Its encoded body is
        # deliberately above the text/hex limit to exercise the image route.
        def png_chunk(tag: bytes, body: bytes) -> bytes:
            return struct.pack(">I", len(body)) + tag + body + struct.pack(">I", zlib.crc32(tag + body))
        width, height = 420, 240
        raster = bytearray()
        for y in range(height):
            raster.append(0)
            for x in range(width):
                dusk = (x - 258) ** 2 + (y - 108) ** 2 < 58 ** 2
                land = y > 160 + 22 * ((x // 55) % 2) + x % 55 // 4
                raster.extend((246, 187, 124) if dusk else (18, 65, 83) if land else (26 + y // 6, 99 + y // 5, 133 + y // 4))
        poster = (b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
                  + png_chunk(b"IDAT", zlib.compress(raster, level=0)) + png_chunk(b"IEND", b""))
        poster_name = "Poster.psd" if xz_tar else "Poster.png"
        if xz_tar:
            stride = 1 + width * 3
            pixels = b"".join(raster[row + 1:row + stride] for row in range(0, len(raster), stride))
            header = struct.pack(">4sH6xHIIHH", b"8BPS", 1, 3, height, width, 8, 3)
            poster = header + bytes(14) + b"".join(pixels[channel::3] for channel in range(3))
        # Two ordinary PDF pages with different solid colors and a known crop.
        page = b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 200] /Contents %d 0 R >>"
        stream = b"<< /Length %d >>\nstream\n%s\nendstream"
        colors = (b"0.15 0.48 0.72 rg 25 25 350 150 re f", b"0.68 0.20 0.08 rg 25 25 350 150 re f")
        objects = [b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
                   page % 5, page % 6, *(stream % (len(content), content) for content in colors)]
        pdf = bytearray(b"%PDF-1.4\n")
        offsets = []
        for number, body in enumerate(objects, start=1):
            offsets.append(len(pdf))
            pdf.extend(b"%d 0 obj\n%s\nendobj\n" % (number, body))
        xref = len(pdf)
        pdf.extend(b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1))
        for offset in offsets:
            pdf.extend(b"%010d 00000 n \n" % offset)
        pdf.extend(b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1, xref))
        invalid_image = b"\x00\xfd\x80\x7fGenerated data with a mismatched filename."
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode="w", format=tarfile.PAX_FORMAT if feature == "compressed-tar" else tarfile.USTAR_FORMAT) as archive:
            for name, body in (("Folder/", None), ("Folder/Empty/", None),
                               ("Folder/Member.txt", b"abc"), ("Note.txt", b"note"),
                               ("Folder/Guide.pdf", pdf),
                               ("Folder/" + poster_name, poster), ("Folder/Broken.png", invalid_image)):
                entry = tarfile.TarInfo(name)
                entry.mode = 0o700 if body is None else 0o600
                entry.type = tarfile.DIRTYPE if body is None else tarfile.REGTYPE
                entry.size = 0 if body is None else len(body)
                if name == "Folder/Member.txt":
                    entry.mtime = 1_700_000_123.125 if feature == "compressed-tar" else 1_700_000_123
                archive.addfile(entry, None if body is None else io.BytesIO(body))
        if feature == "compressed-tar":
            if xz_tar:
                (case / "source/Review.tar.xz").write_bytes(lzma.compress(data.getvalue(), check=lzma.CHECK_CRC64))
            else:
                (case / "source/Review.tar.gz").write_bytes(gzip.compress(data.getvalue(), mtime=0))
            (case / "source/Review bzip2.tbz").write_bytes(bz2.compress(data.getvalue()))
        if feature == "tar-archive":
            (case / "source/Review.tar").write_bytes(data.getvalue())
            with tarfile.open(case / "source/Links.tar", mode="x", format=tarfile.PAX_FORMAT) as archive:
                symbolic = tarfile.TarInfo("Cover link")
                symbolic.type = tarfile.SYMTYPE
                symbolic.linkname = "Artwork/" + "r" * 110 + ".jpg"
                archive.addfile(symbolic)
                hardlink = tarfile.TarInfo("Cover copy")
                hardlink.type = tarfile.LNKTYPE
                hardlink.linkname = "Cover.jpg"
                archive.addfile(hardlink)
            with zipfile.ZipFile(case / "source/Review.zip", mode="x", compression=zipfile.ZIP_DEFLATED) as archive:
                item = zipfile.ZipInfo("Note.txt", date_time=(2024, 2, 29, 13, 34, 56))
                item.compress_type = zipfile.ZIP_DEFLATED
                archive.writestr(item, b"note")
                archive.writestr("Poster.png", poster)
                archive.writestr("Broken.png", invalid_image)
                archive.writestr("Guide.pdf", pdf)
                archive.writestr("Folder/", b"")
                archive.writestr("Folder/Empty/", b"")
                archive.writestr("Folder/Member.txt", b"abc")
    if feature in ("zip-add-copy", "zip-rename-copy", "zip-rename-folder-copy", "zip-remove-copy", "zip-remove-folder-copy", "zip-new-folder-copy") or feature.startswith("zip-update-"):
        folder = case / "source/Input"
        folder.mkdir(mode=0o700)
        # Use an independent, ordinary ZIP producer rather than exercising
        # only the exact flags emitted by Traverse's own creation engine.
        entries = [("Project/", b""), ("Project/Empty/", b""),
                   ("Project/Note.txt", b"inside\n"), ("Project/Other.txt", b"other\n"),
                   ("Top.txt", b"top\n")]
        if feature in ("zip-update-move", "zip-update-copy"):
            entries.extend([("Move Folder/", b""), ("Move Folder/Empty/", b""),
                            ("Move Folder/Member.txt", b"move\n")])
        if feature == "zip-update-copy":
            entries.extend([("Project/Top.txt", b"occupied\n"), ("Project/Top (1).txt", b"reserved\n")])
        if feature == "zip-update-add":
            entries.extend([("Project/Added.txt", b"old\n"), ("Project/Added (1).txt", b"reserved\n"),
                            ("Project/Bundle/Old.txt", b"old tree\n")])
        with zipfile.ZipFile(folder / "Original.zip", mode="x") as archive:
            for name, body in entries:
                entry = zipfile.ZipInfo(name, date_time=(2026, 11, 1, 0, 0, 0))
                entry.create_system = 3
                entry.external_attr = ((0o40700 << 16) | 0x10) if name.endswith("/") else (0o100600 << 16)
                entry.compress_type = zipfile.ZIP_DEFLATED if name == "Project/Note.txt" else zipfile.ZIP_STORED
                if feature == "zip-update-copy" and name == "Top.txt":
                    entry.create_system = 10
                    entry.external_attr = 0x20
                    entry.extra = struct.pack("<HHIHHQQQ", 0x000A, 32, 0, 1, 24, 132_000_000_000_000_000, 0, 0)
                    entry.comment = b"Generated entry comment\xff"
                archive.writestr(entry, body)
    if feature in ("zip-add-copy", "zip-update-add"):
        first = case / "source/Added Parent A"
        tree = case / "source/Added Parent B/Bundle"
        first.mkdir(mode=0o700)
        (tree / "Empty").mkdir(mode=0o700, parents=True)
        (first / "Added.txt").write_bytes(b"added\n")
        (tree / "Child.txt").write_bytes(b"nested\n")
    command = [str(APP / "Contents/MacOS/Mac Explorer"), "--verify-ui", flag]
    if largest_generated:
        command.append(f"--{feature}-only")
    if public_tree or public_archive:
        command.append("--public-tree-candidate")
    if public_archive:
        command.append("--public-tar-file-candidate")
    if feature == "selection-group":
        command += ["--group-mode", mode]
    if feature in ("create-zip", "create-tar", "batch-rename"):
        command += ["--analysis-source", str(case)]
        if feature == "create-tar":
            command.append("--create-tar")
            if gzip_tar: command.append("--gzip-tar")
            if bzip2_tar: command.append("--bzip2-tar")
            if xz_create: command.append("--xz-tar")
    if offscreen:
        command.append("--offscreen")
    if marked_source_create:
        command.append("--marked-source-create")
    if feature == "hover-summary":
        command += ["--hover-readability", "--analysis-source", str(case / "source")]
    if feature == "connection-metadata":
        command += ["--connection-phase", connection_phase]
        if connection_phase == "persistence":
            command.append("--capture-connection-properties")
    if sample_health:
        command.append("--sample-selected-internal-health")
    if random_benchmark:
        command.extend(("--random-benchmark", str(random_benchmark)))
    if quick_mix_benchmark:
        command.append("--quick-mix-benchmark")
    if all_workloads_benchmark:
        command.append("--all-workloads-benchmark")
    if feature == "compressed-tar":
        command.append("--compressed-tar")
        if xz_tar:
            command.append("--xz-tar")
    if feature == "editor-comparison":
        command.append("--editor-comparison-only")
    if typing_only:
        command.append("--editor-typing-only")
    for editor_case_name in editor_cases:
        command.extend(("--editor-case", editor_case_name))
    if operation_case:
        command.extend(("--operation-case", operation_case))
    if feature == "startup-analysis":
        command.append("--startup-data-fallback")
    if feature == "sftp-batch-download":
        command.append("--batch-flow")
        if promise_flow:
            command.append("--promise-flow")
        if external_promise_receiver:
            command += ["--interactive-sftp-promise", "--external-promise-receiver"]
        if folder_flow:
            command.append("--folder-flow")
    if feature == "sftp-connected-actions":
        command += ["--generated-port", str(generated_port), "--generated-fingerprint", generated_fingerprint,
                    "--generated-method", "prompts", "--generated-transfer", "success", "--independent-openssh",
                    "--ordinary-exclusive-upload", "--remote-move-flow" if generated_flow in ("remote-moves", "remote-cut") else "--upload-permission-flow"]
        if generated_flow == "remote-cut":
            command.append("--remote-cut-flow")
    if feature == "smb-transfer-menus":
        command += ["--smb-download-scenario", "menus", "--generated-port", "10445"]
    if feature in ("tool-windows", "window-lifecycle", "pane-motion", "server-prompts", "sftp-profiles"):
        surface = {"tool-windows": "tools", "window-lifecycle": "window-lifecycle", "pane-motion": "pane-motion", "server-prompts": "ssh-prompts", "sftp-profiles": "ssh"}[feature]
        command += ["--motion-surface", surface]
    if feature == "storage-chart":
        command += ["--motion-surface", "chart"]
    if feature == "appearance-motion":
        command += ["--motion-surface", "appearance"]
    if feature == "sidebar-motion":
        command += ["--motion-surface", "sidebar-drag"]
    if feature == "storage-chart-integration":
        command += ["--analysis-source", str(case / "source/Steam"), "--without-chart-captures"]
    if feature == "connect-model":
        command += ["--check-smb-connect-model-only", "--analysis-source", str(case)]
    if feature == "support-details":
        command += ["--analysis-source", str(case)]
        if not offscreen:
            command.append("--capture-support-details")
    if feature == "external-tools":
        command += ["--analysis-source", str(case), "--interactive-external-tools"]
    if feature == "smb-connected-uploads":
        command += ["--live-phase", generated_flow, "--analysis-source", str(case), "--generated-port", str(generated_port)]
    if feature in ("zip-remove-copy", "zip-remove-folder-copy", "zip-update-remove", "zip-update-empty"):
        command.append("--remove-members")
    if feature in ("zip-add-copy", "zip-update-add"):
        command.append("--add-members")
    if feature in ("zip-remove-folder-copy", "zip-update-empty"):
        command.append("--remove-folders")
    if feature in ("zip-rename-folder-copy", "zip-update-folder"):
        command.append("--rename-folder")
    if feature.startswith("zip-update-"):
        command.append("--update-original")
    if feature == "zip-update-tracked":
        command.append("--tracked-zip")
    if tar_editor:
        command.extend(["--tar-editor", "--archive-editor-only"])
        if gzip_tar_editor: command.append("--gzip-tar-editor")
        if bzip2_tar_editor: command.append("--bzip2-tar-editor")
        if xz_tar_editor: command.append("--xz-tar-editor")
        if marked_archive_editor:
            command.append("--marked-archive-editor")
    if native_zip_update:
        command.append("--native-original-update")
    if native_zip_recovery:
        command.append("--interrupt-native-original-update")
    if native_zip_update and feature == "editor-preferences":
        command.append("--archive-editor-only")
    if feature in ("zip-update-new-folder", "zip-new-folder-copy"):
        command.append("--new-folder")
    if feature == "zip-update-duplicate":
        command.append("--duplicate-members")
    if feature == "zip-update-move":
        command.append("--move-members")
    if feature == "zip-update-copy":
        command.append("--clipboard-copy-members")
    if large_interface:
        command.append("--large-interface")
    if feature == "editor-comparison":
        command += ["--motion-mode", motion_mode]
    if feature in ("settings-motion", "help-motion", "tool-windows", "window-lifecycle", "pane-motion", "appearance-motion", "sidebar-motion", "server-prompts", "sftp-profiles", "storage-chart"):
        command += ["--motion-mode", motion_mode]
        if large_interface:
            command += ["--motion-large", "--motion-light"]
    if interactive and feature != "external-tools":
        command.append("--interactive-tar-member-drag" if tar_editor else
                       "--interactive-zip-move" if feature == "zip-update-move" else "--interactive-sidebar-review")
    if motion:
        command.append({
            "sftp-batch-download": "--record-download-motion",
            "connection-fields": "--record-connection-fields",
            "drive-benchmark": "--record-drive-benchmark",
            "remote-properties": "--record-remote-properties",
            "drive-status": "--record-storage-status",
            "analysis-persistence": "--record-analysis-persistence",
            "storage-chart-integration": "--record-chart-integration",
        }.get(feature, "--check-development-motion"))
    env = environment(tooling=False)
    env["MAC_EXPLORER_TEST_ROOT"] = str(case)
    if feature in ("support-details", "archive-export"):
        env["MAC_EXPLORER_STATE_ROOT"] = str(case / "state")
        env["MAC_EXPLORER_CACHE_ROOT"] = str(case / "cache")
    print(f"Native {feature}: {case}", flush=True)
    if feature == "archive-export" and external_promise_receiver:
        phases = ("deliver", "cold-undo")
    elif marked_source_create:
        phases = ("create", "cold-undo")
    elif feature == "analysis-persistence":
        phases = ("unchanged", "unchanged-reopen") if incremental_analysis else ("seed", "reopen", "repair")
    elif feature == "selection-group":
        phases = selection_group_phases
    elif tar_editor and not interactive:
        phases = ("suite", "cold-undo")
    else:
        phases = (None,)
    for phase in phases:
        if feature == "archive-export" and external_promise_receiver:
            phase_command = command + (["--archive-export-cold-undo"] if phase == "cold-undo" else [])
        elif marked_source_create:
            phase_command = command + (["--archive-create-cold-undo"] if phase == "cold-undo" else [])
        elif feature == "selection-group":
            phase_command = command + ["--group-phase", phase]
        elif tar_editor:
            phase_command = command + (["--tar-editor-cold-undo"] if phase == "cold-undo" else [])
        else:
            phase_command = command + ([phase] if phase else [])
        log_name = f"process-{phase}.log" if phase else "process.log"
        with (case / "evidence" / log_name).open("xb") as output:
            if external_promise_receiver and phase != "cold-undo":
                result = _run_generated_finder_promise(phase_command, case, env, output,
                    archive=feature == "archive-export", destination=finder_destination, archive_kinds=archive_kinds)
            else:
                result = subprocess.run(phase_command, cwd=ROOT, env=env, input=private_input,
                                        stdout=output, stderr=subprocess.STDOUT,
                                        timeout=1500 if feature == "smb-connected-uploads" and generated_flow.startswith("download-drops")
                                            else 750 if feature == "sftp-group-upload" and interactive else 240)
        if result.returncode:
            raise RuntimeError(f"Native {feature} {phase or ''} exited with status {result.returncode}; inspect {case / 'evidence'}")
        if tar_editor:
            phase_receipt = case / "evidence" / ("native-editor-preferences-cold.json" if phase == "cold-undo" else "native-editor-preferences.json")
            phase_value = json.loads(phase_receipt.read_text()) if phase_receipt.is_file() else {}
            if phase_value.get("passed") is not True or phase_value.get("actualOwnerDrain") is not True:
                raise RuntimeError(f"Native TAR editor {phase or ''} failed at {phase_value.get('failure', 'missing report')}; inspect {case / 'evidence'}")
            if xz_tar_editor and phase == "suite":
                parent = case / "source/Generated Documents"
                with tarfile.open(parent / "Editor Archive.txz", "r:xz") as edited:
                    expected = {"Generated.json", "Other.json"}
                    if set(edited.getnames()) != expected:
                        raise RuntimeError("TAR.xz editor changed its checked member set")
                    for name in expected:
                        replacement = (b'{"generated":"first archive edit"}\r\n' if name == "Generated.json"
                                       else (parent / name).read_bytes())
                        if edited.extractfile(name).read() != replacement:
                            raise RuntimeError("Independent TAR.xz editor verification failed")
                (case / "evidence/xz-editor-independent.json").write_text(json.dumps({"passed": True, "exactMembers": 2}))
        if feature == "archive-export" and external_promise_receiver:
            name = "native-archive-promise-gesture.json" if phase == "deliver" else "native-archive-promise-cold.json"
            observed = json.loads((case / "evidence" / name).read_bytes())
            if observed.get("passed") is not True or phase == "deliver" and observed.get("completedKinds") != list(archive_kinds):
                raise RuntimeError(f"Archive {phase} did not pass; inspect {case / 'evidence'}")
        elif marked_source_create:
            phase_receipt = case / "evidence/native.json"
            phase_value = json.loads(phase_receipt.read_text()) if phase_receipt.is_file() else {}
            if phase_value.get("passed") is not True or phase_value.get("markedSource") is not True \
                    or phase_value.get("format") != marker["format"] \
                    or (phase == "create" and phase_value.get("coldUndoPending") is not True) \
                    or (phase == "cold-undo" and phase_value.get("coldUndoSucceeded") is not True):
                raise RuntimeError(f"Native {feature} {phase} failed; inspect {case / 'evidence'}")
            if phase == "create":
                warm_receipt = case / "evidence/marked-create.json"
                if warm_receipt.exists():
                    raise RuntimeError("Generated marked Create receipt already exists")
                phase_receipt.rename(warm_receipt)
        elif feature == "analysis-persistence":
            phase_receipt = case / "evidence" / f"persistence-{phase}-result.json"
            phase_value = json.loads(phase_receipt.read_text()) if phase_receipt.is_file() else {}
            if phase_value.get("passed") is not True or phase_value.get("ownerIdle") is not True:
                raise RuntimeError(f"Native {feature} {phase} failed at {phase_value.get('failure', 'missing report')}; inspect {case / 'evidence'}")
        elif feature == "selection-group":
            phase_receipt = case / "evidence" / ("native-selection-group-recover.json" if phase == "recover" else "native-selection-group.json")
            phase_value = json.loads(phase_receipt.read_text()) if phase_receipt.is_file() else {}
            if phase_value.get("passed") is not True or phase_value.get("coordinatorIdle") is not True:
                raise RuntimeError(f"Native {feature} {phase} failed at {phase_value.get('failureStage', 'missing report')}; inspect {case / 'evidence'}")
            expected_clips = (["selection-group-draft", "selection-group-results",
                               "selection-group-new-folder", "selection-group-new-folder-return"]
                              if phase == "suite" and mode == "full-dark" else [])
            if phase == "rename-motion":
                expected_clips = [f"{label}-{view}" for view in ("details", "list", "icons")
                                  for label in ("selection-group-new-folder", "selection-group-new-folder-return")]
            clips = phase_value.get("clips")
            if not isinstance(clips, list) or [clip.get("label") if isinstance(clip, dict) else None for clip in clips] != expected_clips:
                raise RuntimeError(f"Native {feature} {phase} has the wrong recorded action set; inspect {case / 'evidence'}")
            for clip in clips:
                label = clip["label"]
                movie, recording = case / "evidence" / f"{label}.mov", case / "evidence" / f"{label}.json"
                frames = clip.get("frames")
                if clip.get("requestedFPS") != 120 or not isinstance(frames, int) or not 3 <= frames <= 180 \
                        or not isinstance(clip.get("captureGeometry"), dict) \
                        or not movie.is_file() or not recording.is_file() or not 0 < movie.stat().st_size <= 4 << 20:
                    raise RuntimeError(f"Native {feature} {phase} has incomplete bounded movie evidence; inspect {case / 'evidence'}")
                if label.startswith("selection-group-new-folder") and (clip.get("fieldOwnerVerified") is not True
                        or clip.get("fieldPresentBeforeAction") is not True):
                    raise RuntimeError(f"Native {feature} {phase} did not record the visible local filename viewport")
    receipt = case / report if largest_generated or feature in ("trash-command", "operation-access", "archive-pane") \
        else case / "evidence" / report
    value = json.loads(receipt.read_text()) if receipt.is_file() else {}
    if result.returncode or value.get("passed") is not True:
        stage = next((value[key] for key in ("failure", "failureStage", "line", "failureLine", "stage", "failures")
                      if value.get(key) is not None), "unsuccessful native report" if receipt.is_file() else "missing report")
        failure_type = f" ({value['failureType']})" if value.get("failureType") else ""
        raise RuntimeError(f"Native {feature} failed at {stage}{failure_type} (process exit {result.returncode}); "
                           f"inspect {case / 'evidence'}")
    if feature == "editor-lines":
        mode = ("focused-cases" if len(editor_cases) > 1 else "focused-case" if editor_cases else
                "typing-only" if typing_only else "full-line-commands")
        recorded = [case.get("case") for case in value.get("cases", [])]
        if value.get("mode") != mode or (editor_cases and
                                         (len(recorded) != len(editor_cases) or set(recorded) != set(editor_cases))):
            raise RuntimeError("Native editor line check returned different coverage")
        if offscreen and (value.get("modelOnly") is not True or value.get("visibleWindows") != 0):
            raise RuntimeError("Offscreen editor model check did not prove window-free coverage")
    if feature == "operation-access" and value.get("operationCase") != operation_case:
        raise RuntimeError("Native operation-access check returned different coverage")
    if feature == "editor-comparison" and (value.get("focusedComparison") is not True or value.get("actualOwnerDrain") is not True):
        raise RuntimeError(f"Native comparison did not complete its focused flow; inspect {case / 'evidence'}")
    if xz_tar and value.get("archiveName") != "Review.tar.xz":
        raise RuntimeError(f"Native compressed TAR did not exercise XZ; inspect {case / 'evidence'}")
    if all_workloads_benchmark and value.get("workload") != "allWorkloads":
        raise RuntimeError(f"Native benchmark did not exercise All Workloads; inspect {case / 'evidence'}")
    if feature == "storage-chart-integration":
        steam = case / "source/Steam"
        expected = {"steamapps": None, "steamapps/common": None, "steamapps/common/Game": None,
                    "steamapps/common/Game/game.dat": 30, "steamapps/workshop": None,
                    "steamapps/workshop/item.bin": 40}
        actual = {}
        for item in steam.rglob("*"):
            if item.is_symlink():
                raise RuntimeError("Generated chart source gained a symlink")
            if item.is_dir():
                actual[item.relative_to(steam).as_posix()] = None
            elif item.is_file():
                actual[item.relative_to(steam).as_posix()] = item.stat().st_size
            else:
                raise RuntimeError("Generated chart source gained a special entry")
        if actual != expected or (steam / "steamapps/common/Game/game.dat").read_bytes() != b"G" * 30 \
                or (steam / "steamapps/workshop/item.bin").read_bytes() != b"W" * 40:
            raise RuntimeError("Native chart integration changed its exact two-file source")
        if value.get("generated_scans") != 1 or value.get("ordinary_classification_revision") != 4 \
                or value.get("application_layout_capability") is not True \
                or value.get("layout_explanation_capability") is not True \
                or value.get("properties_first_groups") is not True \
                or value.get("properties_viewport_stable") is not True \
                or value.get("cached_root_stale_query_rejected") is not True \
                or value.get("interfacePercent") != (150 if large_interface else 100) \
                or value.get("gate_active") != 0 or value.get("captures") != []:
            raise RuntimeError("Native chart integration report omitted its ordinary worker or first-group checks")
        clips = value.get("motionClips", [])
        if [clip.get("label") for clip in clips] != (["analyzer-folders", "analyzer-drill", "analyzer-back"] if motion else []):
            raise RuntimeError("Native chart integration did not record the requested actions")
        for clip in clips:
            label = clip["label"]
            movie = case / "evidence" / f"{label}.mov"
            if not movie.is_file() or not 0 < movie.stat().st_size <= 4 << 20 \
                    or not (case / "evidence" / f"{label}.capture.json").is_file() \
                    or abs(clip.get("scrollOffsetBefore", 0)) < 20:
                raise RuntimeError(f"Native {label} recording lacks a scrolled viewport; inspect {case / 'evidence'}")
            if not 0 <= clip.get("maximumFeasibleOffsetDrift", float("inf")) < 2:
                raise RuntimeError(f"Native {label} moved the viewport; inspect {case / 'evidence'}")
            if not 0 <= clip.get("chartTopShift", float("inf")) < 2:
                raise RuntimeError(f"Native {label} moved the chart in its viewport; inspect {case / 'evidence'}")
    if external_promise_receiver and feature != "archive-export" and (value.get("actualFinderReceiver") is not True
                                      or value.get("actualReceiverDrag") is not True
                                      or value.get("nativeProviderCallbacks") != 1
                                      or (case / "source/Destination/Generated Promise.txt").exists()):
        raise RuntimeError(f"Generated SFTP Finder promise evidence is incomplete; inspect {case / 'evidence'}")
    if feature == "archive-export":
        original = json.loads((case / "inputs.json").read_bytes())["sourceSHA256"]
        if archive_export_source is None or hashlib.sha256(read_artifact(archive_export_source, 1 << 20)).hexdigest() != original \
                or value.get("archiveFormat") != archive_format or value.get("drained") is not True or value.get("spoolsDrained") is not True:
            raise RuntimeError("Archive export changed its source or retained active work")
        if external_promise_receiver:
            receiver = json.loads((case / "evidence/finder-receiver.json").read_bytes())
            if receiver.get("passed") is not True or value.get("undoneKinds") != list(reversed(archive_kinds)) or finder_destination is None \
                    or not finder_destination.is_dir() or not all(_generated_path_absent(finder_destination / name)
                        for name in ("Generated Promise.txt", "Generated Folder")):
                raise RuntimeError("Archive Finder delivery or matching Undo is incomplete")
        else:
            state = case / "state"
            expected = {"Replay/One.txt": b"Generated first root\n", "Partial/Good.txt": b"Generated first root\n",
                        "Partial/Conflict.txt": b"Existing stays", "ClosedSource/Folder/Member.txt": b"Generated folder member\n"}
            exact = all(read_artifact(state / name, len(body)) == body for name, body in expected.items())
            exact &= not any((state / name).exists() for name in ("Replay/Replay.txt", "Partial/Untouched Folder", "ClosedSource/Late.txt",
                "SessionReuse/Cancelled.txt", "SessionReuse/One.txt", "SessionReuse/Two.txt", "OutOfOrder/Receiver First.txt", "OutOfOrder/Receiver Last.txt"))
            exact &= all(next((state / name).iterdir(), None) is None for name in
                ("Stopped", "BoundParent", "OtherParent", "Busy", "PostedCallback", "ClosedSource/Folder/Empty",
                 "ChosenSyncDestination"))
            if archive_format == "zip":
                exact &= _generated_path_absent(state / "RepeatedSelection/Again.txt")
            keyboard_required = archive_format == "zip" and not offscreen
            if not exact or len(value.get("checks", [])) != 13 \
                    or keyboard_required and value.get("archiveKeyboardMenus") is not True:
                raise RuntimeError("Independent archive callback outputs differ")
    if compiled["productSHA256"] != product_inputs(APP):
        raise RuntimeError("The checked app changed during native acceptance")
    if feature == "sftp-group-upload" and any(
            (case / "source/Local" / name).read_bytes() != body for name, body in upload_bodies.items()):
        raise RuntimeError("Native upload admission changed its generated local originals")
    if feature in ("create-zip", "create-tar"):
        tar_format = "tar.xz" if xz_create else "tar.bz2" if bzip2_tar else "tar.gz" if gzip_tar else "tar"
        verify_native_archive_creation(case, feature, marked_source_create=marked_source_create, tar_format=tar_format)
    if feature == "batch-rename":
        with zipfile.ZipFile(case / "source/Batch Rename.zip") as original, \
             zipfile.ZipFile(case / "evidence/Batch Edited.zip") as edited:
            expected = {("Reviewed " + name if name.startswith("Folder/") or name == "Top.txt" else name): original.read(name)
                        for name in original.namelist()}
            names = edited.namelist()
            if len(set(names)) != len(names) or edited.testzip() is not None \
                    or {name: edited.read(name) for name in names} != expected:
                raise RuntimeError("Independent ZIP batch namespace/contents check failed")
        (case / "evidence/independent-batch.json").write_text(json.dumps({"passed": True, "members": len(names),
            "allNamesAndBodiesExact": True, "ordinaryLocalAndZIPFlow": True}) + "\n")
    if feature.startswith("zip-"):
        if feature == "zip-update-new-folder":
            with zipfile.ZipFile(case / "source/Input/Original.zip") as original, \
                 zipfile.ZipFile(case / "evidence/Grouped Edited.zip") as grouped:
                group_expected = {("Project/Grouped Items/" + name[len("Project/"):] if name in
                                  ("Project/Note.txt", "Project/Other.txt") else name): original.read(name)
                                  for name in original.namelist()}
                group_expected["Project/Grouped Items/"] = b""
                group_names = grouped.namelist()
                if len(group_names) != len(set(group_names)) or grouped.testzip() is not None \
                        or {name: grouped.read(name) for name in group_names} != group_expected:
                    raise RuntimeError("Independent ZIP grouping namespace/CRC/body check failed")
        if feature == "zip-update-add":
            with zipfile.ZipFile(case / "source/Input/Original.zip") as original, \
                 zipfile.ZipFile(case / "evidence/Replacement Edited.zip") as replaced:
                replacement_expected = {name: original.read(name) for name in original.namelist()}
                replacement_expected["Project/Added.txt"] = b"added\n"
                replacement_names = replaced.namelist()
                if len(replacement_names) != len(set(replacement_names)) or replaced.testzip() is not None \
                        or {name: replaced.read(name) for name in replacement_names} != replacement_expected:
                    raise RuntimeError("Independent ZIP replacement namespace/CRC/body check failed")
        with zipfile.ZipFile(case / "source/Input/Original.zip") as original, \
             zipfile.ZipFile(case / "evidence/Edited.zip") as edited:
            expected = {name: original.read(name) for name in original.namelist()}
            if feature == "zip-update-add":
                expected |= {"Project/Added (2).txt": b"added\n", "Project/Bundle (1)/": b"",
                             "Project/Bundle (1)/Empty/": b"", "Project/Bundle (1)/Child.txt": b"nested\n"}
            elif feature == "zip-add-copy":
                expected |= {"Project/Added.txt": b"added\n", "Project/Bundle/": b"",
                             "Project/Bundle/Empty/": b"", "Project/Bundle/Child.txt": b"nested\n"}
            elif feature in ("zip-update-new-folder", "zip-new-folder-copy"):
                expected["Project/Fresh Folder/"] = b""
            elif feature == "zip-update-duplicate":
                expected |= {("Project (1)/" + name[len("Project/"):] if name.startswith("Project/") else "Top (1).txt"): body
                             for name, body in expected.items()}
            elif feature == "zip-update-move":
                expected = {("Project/" + name if name == "Top.txt" or name.startswith("Move Folder/") else name): body
                            for name, body in expected.items()}
            elif feature == "zip-update-copy":
                expected |= {"Project/" + name: body for name, body in expected.items() if name.startswith("Move Folder/")}
                expected["Project/Top (2).txt"] = expected["Top.txt"]
            elif feature in ("zip-remove-folder-copy", "zip-update-empty"):
                expected = {}
            elif feature in ("zip-remove-copy", "zip-update-remove"):
                expected = {name: body for name, body in expected.items()
                            if name not in ("Project/Note.txt", "Project/Other.txt")}
            elif feature in ("zip-rename-folder-copy", "zip-update-folder"):
                expected = {("Renamed Project/" + name[len("Project/"):] if name.startswith("Project/") else name): body
                            for name, body in expected.items()}
            else:
                expected["Project/Renamed.txt"] = expected.pop("Project/Note.txt")
            if len(edited.namelist()) != len(expected) or set(edited.namelist()) != set(expected) or edited.testzip() is not None:
                raise RuntimeError("Independent Python ZIP namespace/CRC check failed")
            if any(edited.read(name) != body for name, body in expected.items()):
                raise RuntimeError("Independent Python ZIP body check failed")
            if feature == "zip-update-copy":
                source_info = original.getinfo("Top.txt")
                for name in ("Top.txt", "Project/Top (2).txt"):
                    info = edited.getinfo(name)
                    if (info.comment, info.extra, info.external_attr, info.create_system) != (
                            source_info.comment, source_info.extra, source_info.external_attr, source_info.create_system):
                        raise RuntimeError("Independent Python ZIP metadata check failed")
        (case / "evidence/independent-zip-edit.json").write_text(json.dumps({"passed": True,
            "producer": "python-zipfile", "records": len(expected), "allBodiesExact": True,
            "windowsMetadataPreserved": feature == "zip-update-copy"}) + "\n")
    if any(hashlib.sha256(read_artifact(ROOT / name, 1 << 20)).hexdigest() != digest
           for name, digest in controller_inputs.items()):
        raise RuntimeError("The native feature controller changed during its check")
    print(f"Native {feature}: passed; evidence {receipt}")
    return case
