"""Synthetic Studio snapshots only. No shell, database or production mount is used."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
from uuid import uuid4

from studio import archive

MAXIMUM = 4 * archive.MIB
CLIP = b"synthetic stored bytes, no codec required for a copy"


class ArchiveTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.volume = self.root / "volume"
        self.volume.mkdir()
        self.backup = self.root / "snapshot"
        self.restored = self.root / "restored"
        self.rows = []
        inventory = patch.object(archive, "inventory", return_value=self.rows)
        self.inventory = inventory.start()
        self.addCleanup(inventory.stop)

    def item(self, state="ready", mode="master", *, protected=False, expired=False, old=False):
        name = str(uuid4())
        path = self.volume / name
        path.mkdir()
        now = int(time.time())
        row = dict(id=len(self.rows) + 1, artifact=name, state=state, mode=mode,
                   bytes=len(CLIP), sha256=hashlib.sha256(CLIP).hexdigest(),
                   protected=protected, expires=now + (-1 if expired else 1) * 3600,
                   modified=now - (172800 if old else 0), revision="f" * 64)
        self.rows.append(row)
        if state == "ready":
            (path / "result.json").write_text("{}")
            if mode != "ideas":
                (path / "video.mp4").write_bytes(CLIP)
                (path / "manifest.json").write_text("{}")
        else:
            (path / "pending.mp4").write_bytes(CLIP)
        if old:
            for file in list(path.iterdir()) + [path]:
                os.utime(file, (row["modified"], row["modified"]))
        return path

    def test_roundtrip(self):
        ready = self.item()
        approved = self.item(protected=True, expired=True)
        ideas = self.item(mode="ideas")
        unfinished = self.item("rendering")
        self.item(mode="sample", expired=True)
        (ready / "progress.json").write_text("{}")

        snapshot = archive.backup(self.volume, self.backup, MAXIMUM)
        self.assertEqual(set(snapshot["files"]), {ready.name, approved.name, ideas.name})
        self.assertEqual(snapshot, archive.verify(self.backup, MAXIMUM))
        self.assertEqual(snapshot, archive.restore(self.backup, self.restored, MAXIMUM))
        self.assertEqual((self.restored / approved.name / "video.mp4").read_bytes(), CLIP)
        self.assertFalse((self.restored / ready.name / "progress.json").exists())
        self.assertFalse((self.restored / unfinished.name).exists())
        self.assertTrue((unfinished / "pending.mp4").exists())
        self.assertFalse((self.restored / ".studio-incomplete").exists())

    def test_modified_upload(self):
        ready = self.item(protected=True)
        (ready / "video.mp4").write_bytes(b"other")
        with self.assertRaises(ValueError):
            archive.backup(self.volume, self.backup, MAXIMUM)
        self.assertFalse((self.backup / "index.json").exists())

    def test_changed_release(self):
        self.item(protected=True)
        archive.backup(self.volume, self.backup, MAXIMUM)
        self.rows[0]["revision"] = "0" * 64
        with self.assertRaises(ValueError):
            archive.restore(self.backup, self.restored, MAXIMUM)
        self.assertFalse(self.restored.exists())

    def test_corrupted_archive(self):
        ready = self.item()
        archive.backup(self.volume, self.backup, MAXIMUM)
        (self.backup / ready.name / "video.mp4").write_bytes(b"truncated")
        with self.assertRaises(ValueError):
            archive.restore(self.backup, self.restored, MAXIMUM)
        self.assertFalse(self.restored.exists())

    def test_first_validation_before_any_write(self):
        self.item()
        archive.backup(self.volume, self.backup, MAXIMUM)
        target = self.restored
        target.mkdir()
        sentinel = target / "keep"
        sentinel.write_text("unchanged")
        with self.assertRaises(ValueError):
            archive.restore(self.backup, target, MAXIMUM)
        self.assertEqual(sentinel.read_text(), "unchanged")
        with self.assertRaises(ValueError):
            archive.backup(self.volume, self.volume / "inside", MAXIMUM)
        with self.assertRaises(ValueError):
            archive.verify(self.backup, 8)

    def test_no_path_traversal_or_links(self):
        asset = self.item()
        archive.backup(self.volume, self.backup, MAXIMUM)
        index = json.loads((self.backup / "index.json").read_text())
        index["files"]["../../tmp"] = index["files"].pop(asset.name)
        (self.backup / "index.json").write_text(json.dumps(index))
        with self.assertRaises(ValueError):
            archive.verify(self.backup, MAXIMUM)
        (asset / "caption.txt").symlink_to(self.backup / "index.json")
        with self.assertRaises((ValueError, OSError)):
            archive.backup(self.volume, self.root / "second", MAXIMUM)

    def test_prune_guards(self):
        expired = self.item(expired=True, old=True)
        cancelled = self.item("cancelled", old=True)
        old_attempt = self.item("retired", old=True)
        active = self.item("rendering", old=True)
        approved = self.item(protected=True, expired=True, old=True)
        current = self.item(mode="sample", old=True)
        recent = self.item("blocked")
        unknown = self.volume / str(uuid4())
        unknown.mkdir()
        self.assertEqual(archive.prune(self.volume, 24), 3)
        self.assertTrue(expired.exists())
        self.assertEqual(archive.prune(self.volume, 24, apply=True), 3)
        for directory in (expired, cancelled, old_attempt):
            self.assertFalse(directory.exists())
        for directory in (approved, current, active, recent, unknown):
            self.assertTrue(directory.exists())
        self.assertEqual(archive.prune(self.volume, 24, apply=True), 0)

    def test_prune_changed_during_check(self):
        asset = self.item("cancelled", old=True)
        self.inventory.side_effect = [self.rows, []]
        with self.assertRaises(ValueError):
            archive.prune(self.volume, 24, apply=True)
        self.assertTrue(asset.exists())

    def test_prune_rejects_link(self):
        asset = self.item("failed", old=True)
        keep = self.root / "keep"
        keep.write_text("unchanged")
        (asset / "video.mp4").symlink_to(keep)
        stamp = self.rows[0]["modified"]
        os.utime(asset, (stamp, stamp))
        with self.assertRaises(ValueError):
            archive.prune(self.volume, 24, apply=True)
        self.assertEqual(keep.read_text(), "unchanged")


def isolated_database_check():
    """Extra integration command for tests/compose.yaml, only inside its throwaway network."""
    expected = {"PGHOST": "db", "PGUSER": "atlas_test", "PGDATABASE": "atlas_test"}
    for key, value in expected.items():
        if os.getenv(key) != value:
            raise SystemExit(f"Studio archive tests require {key}={value} in the disposable service")

    def command(*args, **opts):
        subprocess.run(args, timeout=90, check=True, stdout=subprocess.DEVNULL, **opts)

    seed = """
        DO $$
        DECLARE
            src updates;
            pid uuid;
            jid bigint;
            other bigint;
            synthetic jsonb := '{"live":false,"platform":"telegram"}';
            data bytea := convert_to('archive fixture','UTF8');
        BEGIN
            INSERT INTO owners VALUES(98024,98025,98025);
            INSERT INTO provider_profiles(bot_id,owner_id,settings)
                VALUES(98024,98025,'{"name":"demo","model":"test","protocol":"responses",
                        "base_url":"https://example.org","secret_ref":"fixture"}');
            INSERT INTO provider_routes SELECT bot_id,owner_id,'chat',id FROM provider_profiles WHERE bot_id=98024;
            PERFORM sync_chat_profile(98024,98025);
            PERFORM enqueue(98024,98025,'{"topic_id":3,"kind":"text","update_id":1,"text":"/studio scales"}',100);
            PERFORM enqueue(98024,98025,'{"topic_id":3,"kind":"text","update_id":2,"text":"/studio silent"}',100);
            SELECT * INTO STRICT src FROM updates WHERE bot_id=98024 AND update_id=1;
            SELECT id INTO STRICT jid FROM jobs WHERE bot_id=98024 AND update_id=1;
            SELECT id INTO STRICT other FROM jobs WHERE bot_id=98024 AND update_id=2;
            INSERT INTO studio_projects(space_id,generation,profile_revision,source)
                VALUES(src.memory_id,src.memory_generation,src.profile_revision,'{}') RETURNING id INTO pid;
            INSERT INTO studio_versions(id,project_id,version,change,brief,result)
                VALUES(jid,pid,1,'original','{}',jsonb_build_object('manifest',
                    jsonb_build_object('bytes',length(data),'sha256',encode(sha256(data),'hex'))));
            INSERT INTO studio_versions(id,project_id,version,change,brief,parent)
                VALUES(other,pid,2,'silent','{}',jid);
            INSERT INTO studio_renders(version_id,state,mode,attempt,artifact)
                VALUES(jid,'ready','master',1,gen_random_uuid()),
                      (other,'rendering','master',1,gen_random_uuid());
            UPDATE studio_renders SET artifact=gen_random_uuid(),attempt=2 WHERE version_id=other;
            INSERT INTO studio_releases(version_id,target,package,state,approved_by,approval)
                VALUES(jid,-10012345,synthetic,'approved',jid,sha256(convert_to(synthetic::text,'UTF8')));
        END $$;
    """
    source_db = "studio_source_" + uuid4().hex
    recovered_db = "studio_recovery_" + uuid4().hex
    command("createdb", source_db)
    command("createdb", recovered_db)
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp).resolve()
        volume = root / "volume"
        snapshot = root / "copy"
        with patch.dict(os.environ, {"PGDATABASE": source_db}):
            command("psql", "-Xq", "-v", "ON_ERROR_STOP=1", "-f", "migrations/telegram/apply.sql")
            command("psql", "-Xq", "-v", "ON_ERROR_STOP=1", input=seed, text=True)
            rows = archive.inventory()
            assert sorted(row["state"] for row in rows) == ["ready", "rendering", "retired"]
            ready = next(row for row in rows if row["state"] == "ready")
            assert ready["protected"]
            assets = volume / ready["artifact"]
            assets.mkdir(parents=True)
            (assets / "video.mp4").write_bytes(b"archive fixture")
            (assets / "manifest.json").write_text("{}")
            (assets / "result.json").write_text("{}")
            command("pg_dump", "-Fc", "-f", root / "snapshot.dump", source_db)
            index = archive.backup(volume, snapshot, MAXIMUM)
        with patch.dict(os.environ, {"PGDATABASE": recovered_db}):
            command("pg_restore", "--exit-on-error", "-d", recovered_db, root / "snapshot.dump")
            assert index == archive.restore(snapshot, root / "restored", MAXIMUM)
            assert (root / "restored" / ready["artifact"] / "video.mp4").read_bytes() == b"archive fixture"
            command("psql", "-Xq", "-v", "ON_ERROR_STOP=1", input="UPDATE studio_releases SET state='revoked';", text=True)
            try:
                archive.verify(snapshot, MAXIMUM, database=True)
            except ValueError:
                print("Studio archive: approved package and interrupted render restored, altered receipt rejected")
                return
            raise AssertionError("changed approval accepted")


if __name__ == "__main__":
    if sys.argv[1:] == ["--database"]:
        isolated_database_check()
    else:
        unittest.main()
