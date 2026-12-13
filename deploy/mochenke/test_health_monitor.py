from __future__ import annotations

import unittest
import time
from argparse import Namespace
from unittest.mock import patch

import health_monitor


def monitor_args() -> Namespace:
    return Namespace(
        base_url="https://mochenke.invalid",
        api_base_url="https://mochenke.invalid/v1",
        ssh_target="",
        ssh_key="",
        local=False,
        min_disk_mib=256,
        min_memory_mib=256,
        max_load=4.0,
        max_backup_age_hours=30,
    )


class HealthMonitorTests(unittest.TestCase):
    @patch("health_monitor.certificate_days", return_value=60)
    @patch(
        "health_monitor.public_settings",
        return_value={"site_name": "墨尘AI", "version": "test", "payment_enabled": False},
    )
    @patch("health_monitor.http_check", return_value={"ok": True, "status": 200})
    def test_public_checks_pass(self, *_mocks) -> None:
        result = health_monitor.evaluate(monitor_args())
        self.assertEqual("ok", result["status"])
        self.assertFalse(result["critical"])

    @patch("health_monitor.certificate_days", return_value=60)
    @patch(
        "health_monitor.public_settings",
        return_value={"site_name": "墨尘AI", "version": "test", "payment_enabled": False},
    )
    @patch("health_monitor.http_check", return_value={"ok": False, "status": 503})
    def test_http_failure_is_critical(self, *_mocks) -> None:
        result = health_monitor.evaluate(monitor_args())
        self.assertEqual("critical", result["status"])
        self.assertTrue(any("HTTP health failed" in alert for alert in result["alerts"]))

    @patch("health_monitor.certificate_days", return_value=60)
    @patch(
        "health_monitor.public_settings",
        return_value={"site_name": "墨尘AI", "version": "test", "payment_enabled": True},
    )
    @patch("health_monitor.http_check", return_value={"ok": True, "status": 200})
    def test_payment_switch_is_alerted(self, *_mocks) -> None:
        result = health_monitor.evaluate(monitor_args())
        self.assertTrue(result["critical"])
        self.assertIn("payment switch is enabled", result["alerts"])

    @patch("health_monitor.urllib.request.urlopen")
    def test_webhook_delivery(self, urlopen_mock) -> None:
        response = urlopen_mock.return_value.__enter__.return_value
        response.status = 204
        health_monitor.send_webhook("https://alerts.invalid/hook", {"status": "critical"})
        urlopen_mock.assert_called_once()

    def test_email_transition_critical_and_recovery(self) -> None:
        critical = {"status": "critical"}
        healthy = {"status": "ok"}
        self.assertEqual(
            "critical",
            health_monitor.email_alert_event(critical, {"status": "ok"}, 6),
        )
        self.assertEqual(
            "critical",
            health_monitor.email_alert_event(
                critical,
                {"status": "critical", "last_alert_epoch": time.time() - 7 * 3600},
                6,
            ),
        )
        self.assertIsNone(
            health_monitor.email_alert_event(
                critical,
                {"status": "critical", "last_alert_epoch": time.time()},
                6,
            )
        )
        self.assertEqual(
            "recovery",
            health_monitor.email_alert_event(healthy, {"status": "critical"}, 6),
        )


if __name__ == "__main__":
    unittest.main()
