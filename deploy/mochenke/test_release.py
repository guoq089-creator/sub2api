from __future__ import annotations

import hashlib
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import release


def valid_manifest() -> dict:
    return {
        "schema_version": 1,
        "release_id": "r17-test",
        "version": "0.2.27-mochenke-r17-test",
        "runtime_version": "0.2.27-mochenke-r14-model-allowlist",
        "image": "mochenke/sub2api:r17-test",
        "image_id": "sha256:" + "a" * 64,
        "previous_image": "mochenke/sub2api:r16-test",
        "previous_version": "0.2.27-mochenke-r14-model-allowlist",
        "database_backup_required": True,
        "database_backup_sha256": "",
        "migrations": [],
        "staging": {"evidence_sha256": "b" * 64},
    }


class ReleaseManifestTests(unittest.TestCase):
    def write_manifest(self, data: dict) -> Path:
        directory = Path(self.temp.name)
        path = directory / "manifest.json"
        path.write_text(json.dumps(data), encoding="utf-8")
        return path

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()

    def tearDown(self) -> None:
        self.temp.cleanup()

    def test_valid_manifest_is_accepted(self) -> None:
        manifest = release.validate_manifest(self.write_manifest(valid_manifest()))
        self.assertEqual("r17-test", manifest["release_id"])

    def test_mutable_image_tag_is_rejected(self) -> None:
        data = valid_manifest()
        data["image_id"] = "r17-test"
        with self.assertRaisesRegex(release.ReleaseError, "immutable sha256"):
            release.validate_manifest(self.write_manifest(data))

    def test_destructive_or_unproven_migration_is_rejected(self) -> None:
        data = valid_manifest()
        data["migrations"] = [
            {
                "filename": "999_drop_column.sql",
                "class": "destructive",
                "old_version_readable": False,
                "destructive_sql_detected": True,
            }
        ]
        with self.assertRaisesRegex(release.ReleaseError, "not proven rollback-compatible"):
            release.verify_migrations(data)

    def test_staging_evidence_accepts_candidate_image_id(self) -> None:
        data = valid_manifest()
        evidence = {
            "version": data["version"],
            "candidate_image_id": data["image_id"],
            "staging_passed": True,
            "core_smoke_passed": True,
            "homepage_rendered": True,
            "login_page_rendered": True,
            "model_plaza_loaded": True,
            "old_version_reads_migrated_db": True,
            "rollback_image_started": True,
        }
        evidence_path = Path(self.temp.name) / "evidence.json"
        evidence_path.write_text(json.dumps(evidence), encoding="utf-8")
        data["staging"]["evidence_sha256"] = hashlib.sha256(evidence_path.read_bytes()).hexdigest()
        verified = release.verify_staging_evidence(data, evidence_path)
        self.assertEqual(data["image_id"], verified["candidate_image_id"])

    def test_backup_requires_known_hash(self) -> None:
        data = valid_manifest()
        backup = Path(self.temp.name) / "backup.gpg"
        backup.write_bytes(b"x" * 20_000)
        data["database_backup_sha256"] = ""
        with self.assertRaisesRegex(release.ReleaseError, "no recorded SHA-256"):
            release.validate_backup(data, backup)

        expected = hashlib.sha256(backup.read_bytes()).hexdigest()
        data["database_backup_sha256"] = expected
        self.assertEqual(expected, release.validate_backup(data, backup))

    @patch("release.mail_alert.send_email", return_value={"success": True})
    @patch("release.mail_alert.SMTPConfig.from_environment")
    def test_release_event_uses_email_channel(self, config_mock, send_mock) -> None:
        with patch.dict("os.environ", {"MOCHENKE_ALERT_SMTP_HOST": "smtp.invalid"}, clear=False):
            self.assertTrue(
                release.notify_release_event(
                    "switch_success",
                    "test",
                    {"release_id": "r17-test"},
                )
            )
        config_mock.assert_called_once()
        send_mock.assert_called_once()


if __name__ == "__main__":
    unittest.main()
