"""Offline Studio volume maintenance. Stop writers and pair the snapshot with the Atlas pg_dump."""

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import time
from uuid import UUID

MIB = 1024 * 1024
MAX_INDEX = 16 * MIB
MAX_FILE = 96 * MIB
MAX_RECORDS = 10000
MEDIA = {"video.mp4", "manifest.json"}
ASSETS = MEDIA | {"brief.json", "facts.json", "graph.json", "timeline.json", "quality.json",
                  "plan.json", "usage.json", "package.json", "result.json", "caption.txt",
                  "speech.vtt", "speech.srt", "speech.txt", "start.jpg", "middle.jpg",
                  "result.jpg", "cover.jpg"}
SCRATCH = {"pending.mp4", "picture.mp4", "next.json", "progress.json", "music.wav"}
TERMINAL = {"cancelled", "blocked", "failed", "retired"}
DIRECTORY = os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY

# Only technical identifiers, hashes and retention information cross this boundary.
# Old attempts survive a new lease in studio_log. Unrelated UUID folders are never candidates.
INVENTORY = """
WITH items AS (
    SELECT r.artifact, v.id, r.state, r.mode,
           extract(epoch FROM r.updated_at)::bigint AS modified,
           extract(epoch FROM v.expires_at)::bigint AS expires,
           v.result #>> '{manifest,sha256}' AS sha256, (v.result #>> '{manifest,bytes}')::bigint AS bytes,
           EXISTS (SELECT FROM studio_releases d WHERE d.version_id=v.id AND d.state IN
                   ('awaiting_approval','approved','scheduled','sending','unknown','needs_manual_finish'))
           OR EXISTS (SELECT FROM studio_versions x JOIN studio_renders y ON y.version_id=x.id
                      WHERE x.parent=v.id AND y.state IN ('queued','planning','validating','rendering','checking'))
           OR EXISTS (SELECT FROM outbox q JOIN external_operations e ON e.job_id=q.job_id AND e.operation=q.kind
                      WHERE q.payload #>> '{studio,artifact}'=r.artifact::text AND e.state IN ('pending','unknown'))
               AS protected,
           encode(sha256(convert_to(jsonb_build_array(
               v.project_id,v.version,v.parent,v.brief,v.result,r.attempt,
               (SELECT jsonb_agg(jsonb_build_array(d.id,d.state,d.package,d.approval,d.external_id)
                                 ORDER BY d.id)
                  FROM studio_releases d WHERE d.version_id=v.id)
           )::text,'UTF8')),'hex') AS revision
      FROM studio_renders r JOIN studio_versions v ON v.id=r.version_id
    UNION ALL
    SELECT l.artifact,l.version_id,'retired','',extract(epoch FROM max(l.at))::bigint,
           0,NULL,NULL,false,NULL
      FROM studio_log l JOIN studio_renders r ON r.version_id=l.version_id
     WHERE l.artifact IS NOT NULL AND r.artifact IS DISTINCT FROM l.artifact
     GROUP BY l.artifact,l.version_id
)
SELECT to_json(items) FROM items ORDER BY id,artifact LIMIT 10001
"""


def check(condition, reason):
    if not condition:
        raise ValueError(reason)


def inventory():
    command = ["psql", "-X", "-w", "-qAt", "-v", "ON_ERROR_STOP=1", "-c", INVENTORY]
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            timeout=45, check=True, env={**os.environ, "PGCONNECT_TIMEOUT": "5"})
    rows = [json.loads(line) for line in result.stdout.splitlines()]
    check(len(rows) <= MAX_RECORDS, "Слишком много попыток для одного снимка.")
    return rows


def _identity(rows):
    return hashlib.sha256(json.dumps(rows, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def _artifact(name):
    check(isinstance(name, str) and str(UUID(name)) == name, "Ожидается UUID артефакта.")
    return name


def _root(path):
    path = Path(path).absolute()
    check(path != Path("/") and path.resolve(strict=True) == path and path.is_dir(),
          "Нужен существующий каталог без символьных ссылок.")
    return path


def _target(source, destination):
    destination = Path(destination).absolute()
    check(destination.name not in ("", ".", "..") and source != destination
          and source not in destination.parents and destination not in source.parents,
          "Том и снимок должны лежать в отдельных каталогах.")
    if destination.parent != Path("/"):
        _root(destination.parent)
    if not destination.exists():
        destination.mkdir(mode=0o700)
    destination = _root(destination)
    check(not any(destination.iterdir()), "Каталог назначения не пуст.")
    return destination


@contextmanager
def _directory(path):
    fd = os.open(path, DIRECTORY)
    try:
        yield fd
    finally:
        os.close(fd)


def _regular(info, limit):
    check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_size <= limit,
          "Опасный тип файла, ссылка или превышен лимит размера.")


def _file(fd, name, destination, remaining):
    handle = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
    with os.fdopen(handle, "rb") as src:
        before = os.fstat(handle)
        _regular(before, min(MAX_FILE, remaining))
        digest = hashlib.sha256()
        output = None
        count = 0
        try:
            if destination:
                output = (destination / name).open("xb")
            while chunk := src.read(MIB):
                count += len(chunk)
                check(count <= before.st_size, "Файл изменился во время копирования.")
                digest.update(chunk)
                if output:
                    output.write(chunk)
            if output:
                output.flush()
                os.fsync(output.fileno())
        finally:
            if output:
                output.close()
        check(count == before.st_size and os.fstat(handle).st_mtime_ns == before.st_mtime_ns,
              "Файл изменился во время копирования.")
        return {"bytes": count, "sha256": digest.hexdigest()}


def _retained(rows, as_of):
    retained = {}
    for row in rows:
        if row["state"] != "ready" or (row["expires"] <= as_of and not row["protected"]):
            continue
        key = _artifact(row["artifact"])
        check(key not in retained, "Повтор идентификатора артефакта.")
        retained[key] = row
    return retained


def _transfer(source, names, maximum, destination=None, *, from_volume=False):
    files = {}
    remaining = maximum
    for name in sorted(names):
        _artifact(name)
        target = destination / name if destination else None
        with _directory(source / name) as folder:
            contents = set(os.listdir(folder))
            if from_volume:
                contents -= SCRATCH
            check("result.json" in contents and contents <= ASSETS, "Состав артефакта не подтверждён.")
            if target:
                target.mkdir(mode=0o700)
            files[name] = {}
            for entry in sorted(contents):
                measured = _file(folder, entry, target, remaining)
                remaining -= measured["bytes"]
                files[name][entry] = measured
    return files


def _match(index, rows):
    check(index["catalog"] == _identity(rows), "Версии, попытки или согласования PostgreSQL не совпали со снимком.")
    expected = _retained(rows, index["as_of"])
    check(set(expected) == set(index["files"]), "Архив не совпадает с перечнем готовых версий.")
    for name, row in expected.items():
        assets = index["files"][name]
        if row["mode"] == "ideas":
            check(not MEDIA.intersection(assets), "В архиве идей оказалось видео.")
            continue
        expected_video = {"sha256": row["sha256"], "bytes": row["bytes"]}
        check(MEDIA <= assets.keys() and assets["video.mp4"] == expected_video and row["bytes"] > 0,
              "Видео не совпадает с одобренными данными PostgreSQL.")


def backup(volume, snapshot, maximum):
    source = _root(volume)
    rows = inventory()
    as_of = int(time.time())
    target = _target(source, snapshot)
    files = _transfer(source, _retained(rows, as_of), maximum, target, from_volume=True)
    index = {"v": 1, "as_of": as_of, "catalog": _identity(rows), "files": files}
    _match(index, inventory())

    data = json.dumps(index, sort_keys=True, separators=(",", ":")).encode()
    check(len(data) <= MAX_INDEX, "Слишком большой индекс архива.")
    with (target / "pending.json").open("xb") as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    (target / "pending.json").rename(target / "index.json")
    return index


def verify(snapshot, maximum, database=False):
    source = _root(snapshot)
    handle = os.open(source / "index.json", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(handle, "rb") as stream:
        _regular(os.fstat(handle), MAX_INDEX)
        index = json.loads(stream.read(MAX_INDEX + 1))
    check(index["v"] == 1 and isinstance(index["files"], dict) and len(index["files"]) <= MAX_RECORDS
          and type(index["as_of"]) is int and 0 < index["as_of"] <= int(time.time()) + 300,
          "Некорректный индекс.")
    check(set(os.listdir(source)) == set(index["files"]) | {"index.json"}, "В снимке изменился набор каталогов.")
    measured = _transfer(source, index["files"], maximum)
    check(measured == index["files"], "Контрольные суммы снимка не совпали.")
    if database:
        _match(index, inventory())
    return index


def restore(snapshot, volume, maximum):
    source = _root(snapshot)
    index = verify(source, maximum, database=True)
    target = _target(source, volume)
    marker = target / ".studio-incomplete"
    marker.touch(exist_ok=False)
    measured = _transfer(source, index["files"], maximum, target)
    check(measured == index["files"] == _transfer(target, index["files"], maximum),
          "Повторное чтение обнаружило повреждение.")
    _match(index, inventory())
    marker.unlink()
    return index


def prune(volume, hours, apply=False):
    root = _root(volume)
    check(1 <= hours <= 8760, "Укажите от 1 до 8760 часов.")
    rows = inventory()
    now = int(time.time())
    before = now - hours * 3600
    candidates = []
    for row in rows:
        expired = row["state"] == "ready" and row["expires"] <= now
        if row["protected"] or not row["artifact"] or row["modified"] > before:
            continue
        if not expired and row["state"] not in TERMINAL:
            continue
        path = root / _artifact(row["artifact"])
        if not path.exists():
            continue
        with _directory(path) as folder:
            info = os.fstat(folder)
            contents = set(os.listdir(folder))
            if info.st_mtime > before or not contents <= ASSETS | SCRATCH:
                continue
            stats = [os.stat(file, dir_fd=folder, follow_symlinks=False) for file in contents]
            for item in stats:
                _regular(item, MAX_FILE)
            if all(item.st_mtime <= before for item in stats):
                candidates.append((path, info, contents))

    if apply and candidates:
        check(rows == inventory(), "Состояние изменилось. Повторите после остановки обработчиков.")
        for path, info, contents in candidates:
            with _directory(path) as folder:
                check(os.path.samestat(info, os.fstat(folder)) and set(os.listdir(folder)) == contents,
                      "Во время проверки каталог изменился.")
                for file in contents:
                    item = os.stat(file, dir_fd=folder, follow_symlinks=False)
                    _regular(item, MAX_FILE)
                    check(item.st_mtime <= before, "Появился новый файл.")
                for file in contents:
                    os.unlink(file, dir_fd=folder)
            path.rmdir()
    return len(candidates)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("backup", "verify", "restore", "prune"))
    parser.add_argument("snapshot", nargs="?", type=Path)
    parser.add_argument("--volume", type=Path, default=Path("/studio"))
    parser.add_argument("--max-mib", type=int, default=8192)
    parser.add_argument("--ttl-hours", type=int, default=24)
    parser.add_argument("--database", action="store_true")
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    if (args.action == "prune") != (args.snapshot is None) or (args.apply and args.action != "prune"):
        parser.error("Укажите отдельный каталог снимка для backup, verify или restore. --apply доступен только для prune.")
    if not 1 <= args.max_mib <= 1048576:
        parser.error("Лимит копии должен быть от 1 до 1048576 МиБ.")

    os.umask(0o077)
    maximum = args.max_mib * MIB
    try:
        if args.action == "prune":
            total = prune(args.volume, args.ttl_hours, args.apply)
            print("Удалено каталогов" if args.apply else "Кандидатов на удаление", total)
            return
        if args.action == "backup":
            result = backup(args.volume, args.snapshot, maximum)
        elif args.action == "restore":
            result = restore(args.snapshot, args.volume, maximum)
        else:
            result = verify(args.snapshot, maximum, args.database)
        print("Проверено артефактов", len(result["files"]))
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        raise SystemExit(f"Операция Studio остановлена ({type(error).__name__}). Проверьте БД, снимок и том.") from None


if __name__ == "__main__":
    main()
