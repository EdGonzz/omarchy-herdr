import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
MOCK = r'''
import json, os, pathlib, sys
name, args = pathlib.Path(sys.argv[0]).name, sys.argv[1:]
with open(os.environ["MOCK_CALLS"], "a") as log:
    log.write(json.dumps([name, *args]) + "\n")
if name == "setsid":
    os.execvp(args[0], args)
config = json.loads(pathlib.Path(os.environ["MOCK_CONFIG"]).read_text())
reply = config.get(name + " " + (args[0] if args else ""), config.get(name, {"code": 1}))
marker = pathlib.Path(os.environ["MOCK_CONFIG"] + ".started")
if reply.get("start"):
    marker.touch()
if reply.get("needs_start") and not marker.exists():
    sys.exit(1)
sys.stdout.write(reply.get("stdout", ""))
sys.exit(reply.get("code", 0))
'''


class PluginTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.bin = self.directory / "bin"
        self.bin.mkdir()
        for name in ("state.sh", "focus-agent.sh"):
            shutil.copy2(ROOT / name, self.directory / name)
        for name in ("herdr-core", "hc", "herdr", "ssh", "herdr-app", "herdr-gui",
                     "hyprctl", "ps", "setsid", "foot", "xdg-terminal-exec"):
            executable = self.bin / name
            executable.write_text(f"#!{sys.executable}\n{MOCK}")
            executable.chmod(0o755)
        self.config = {}
        self.config_path = self.directory / "config.json"
        self.calls_path = self.directory / "calls.jsonl"
        self.state_home = self.directory / "state"
        self.state_home.mkdir()
        self.env = {**os.environ, "PATH": f"{self.bin}:/usr/bin:/bin",
                    "MOCK_CONFIG": str(self.config_path), "MOCK_CALLS": str(self.calls_path),
                    "XDG_STATE_HOME": str(self.state_home)}
        self.env.pop("HC_TERMINAL_SOCKET", None)

    def write_terminals(self, terminals):
        directory = self.state_home / "herdr-core" / "default"
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "terminals.json").write_text(json.dumps({"terminals": terminals}))

    def reply(self, command, value, **options):
        self.config[command] = {"stdout": json.dumps(value), **options}

    def run_script(self, name, *args):
        self.config_path.write_text(json.dumps(self.config))
        return subprocess.run([str(self.directory / name), *args], env=self.env,
                              capture_output=True, text=True, timeout=10)

    def state(self, *args):
        result = self.run_script("state.sh", *args)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def calls(self):
        return [json.loads(line) for line in self.calls_path.read_text().splitlines()]

    def test_core_aggregates_remote_agents_and_skips_shells_and_finished_terminals(self):
        self.reply("herdr-core", {"terminals": [
            {"address": "t1", "status": "working", "cwd": "/work/api"},
            {"address": "vps/t2", "status": "blocked", "where": "Remote / Review"},
            {"address": "t3", "agent": "fish", "state": "live"},
            {"address": "t4", "status": "done", "state": "finished"},
        ], "machines": [{"name": "vps", "state": "connected"}]})
        (self.directory / "remote-hosts").write_text("vps\n")
        state = self.state()
        self.assertTrue(state["online"])
        self.assertTrue(state["remoteEnabled"])
        self.assertEqual((state["total"], state["working"], state["blocked"]), (2, 1, 1))
        self.assertEqual(state["agents"][0]["terminalId"], "vps/t2")
        self.assertEqual(state["agents"][0]["host"], "vps")
        self.assertEqual(state["agents"][0]["backend"], "core")
        self.assertFalse(any(call[0] in ("ssh", "herdr") for call in self.calls()))

    def test_core_carries_status_time_from_the_state_file(self):
        self.write_terminals({
            "1": {"address": "t1", "status": {"state": "working"}, "status_ms": 1700000000000},
            "2": {"address": "t2", "status": "done", "status_ms": 1700000001000},
        })
        self.reply("herdr-core", {"terminals": [
            {"address": "t1", "status": "working"},
            {"address": "t2", "status": "done"},
        ]})
        state = self.state()
        self.assertEqual(state["agents"][0]["statusMs"], 1700000000000)
        self.assertEqual(state["agents"][1]["statusMs"], 1700000001000)

    def test_core_omits_status_time_when_absent_stale_or_stale_state(self):
        self.write_terminals({
            "1": {"address": "t1", "status": {"state": "working"}, "status_ms": None},
            "2": {"address": "t2", "status": "idle", "status_ms": 1700000002000},
            "3": {"address": "t3", "status": "working", "status_ms": 1700000003000},
        })
        self.reply("herdr-core", {"terminals": [
            {"address": "t1", "status": "working"},
            {"address": "t2", "status": "done"},
            {"address": "t3", "status": "working"},
            {"address": "vps/t3", "status": "working"},
        ]})
        state = self.state()
        by_id = {agent["terminalId"]: agent for agent in state["agents"]}
        self.assertIsNone(by_id["t1"]["statusMs"])
        self.assertIsNone(by_id["t2"]["statusMs"])
        self.assertIsNone(by_id["vps/t3"]["statusMs"])
        self.assertEqual(by_id["t3"]["statusMs"], 1700000003000)

    def test_core_survives_an_unreadable_or_partial_state_file(self):
        directory = self.state_home / "herdr-core" / "default"
        directory.mkdir(parents=True)
        (directory / "terminals.json").write_text('{"terminals": {"1": ')
        self.reply("herdr-core", {"terminals": [{"address": "t1", "status": "working"}]})
        state = self.state()
        self.assertEqual(state["working"], 1)
        self.assertIsNone(state["agents"][0]["statusMs"])

    def test_legacy_agents_report_no_status_time(self):
        self.reply("herdr", {"result": {"agents": [
            {"pane_id": "tab1:pane2", "agent_status": "working", "cwd": "/work/api"}
        ]}})
        self.write_terminals({"1": {"address": "tab1:pane2", "status": "working",
                                    "status_ms": 1700000000000}})
        state = self.state()
        self.assertIsNone(state["agents"][0]["statusMs"])

    def test_core_accepts_full_status_records_and_counts_errors_and_unknown_states(self):
        self.reply("herdr-core", {"terminals": [
            {"address": "t1", "status": {"state": "error"}, "name": "<img src='x'>"},
            {"address": "t2", "status": {"state": "idle"}, "cwd": "/old",
             "foreground": {"cwd": "/work/current"}},
            {"address": "t3", "status": "new-status"},
        ]})
        state = self.state()
        self.assertEqual((state["errors"], state["idle"], state["unknown"]), (1, 1, 1))
        self.assertEqual(state["agents"][0]["name"], "<img src='x'>")
        self.assertEqual(state["agents"][1]["cwd"], "/work/current")

    def test_empty_core_is_online_and_does_not_fall_back_to_stale_legacy_server(self):
        self.reply("herdr-core", {"terminals": [], "machines": []})
        state = self.state()
        self.assertTrue(state["online"])
        self.assertEqual(state["total"], 0)
        self.assertEqual(self.calls(), [["herdr-core", "server", "status", "--json"],
                                       ["herdr-core", "ls", "--json"]])

    def test_polling_does_not_start_a_stopped_core(self):
        self.config["herdr-core server"] = {"code": 1}
        self.reply("herdr-core ls", {"terminals": []})
        self.reply("herdr", {"result": {"agents": []}})
        self.assertTrue(self.state()["online"])
        self.assertFalse(any(call[:2] == ["herdr-core", "ls"] for call in self.calls()))

    def test_hc_only_installation(self):
        (self.bin / "herdr-core").unlink()
        # Hide the real herdr-core binary on this development machine.
        self.env["PATH"] = str(self.bin)
        for name in ("bash", "dirname", "mktemp", "timeout", "jq", "touch", "find", "rm"):
            (self.bin / name).symlink_to(shutil.which(name))
        self.reply("hc", {"terminals": [{"address": "t1", "status": "done"}]})
        self.assertEqual(self.state()["done"], 1)

    def test_malformed_core_response_falls_back_to_legacy(self):
        self.reply("herdr-core", {"error": "unavailable"})
        self.reply("herdr", {"result": {"agents": [
            {"pane_id": "tab1:pane2", "agent_status": "working", "cwd": "/work/api"}
        ]}})
        state = self.state()
        self.assertEqual(state["working"], 1)
        self.assertEqual(state["agents"][0]["paneId"], "tab1:pane2")
        self.assertEqual(state["agents"][0]["backend"], "herdr")

    def test_legacy_remote_hosts_and_offline_local(self):
        (self.directory / "remote-hosts").write_text("# comment\n vps # remote\n")
        self.reply("ssh", {"result": {"agents": [{"pane_id": "a:b", "agent_status": "idle"}]}})
        state = self.state()
        self.assertTrue(state["online"])
        self.assertTrue(state["remoteEnabled"])
        self.assertEqual(state["agents"][0]["host"], "vps")
        self.assertIn("BatchMode=yes", next(call for call in self.calls() if call[0] == "ssh"))

    def test_failed_or_invalid_backends_are_offline(self):
        self.config["herdr"] = {"stdout": "not json"}
        state = self.state()
        self.assertFalse(state["online"])
        self.assertEqual(state["agents"], [])

    def test_core_focus_uses_gui_and_raises_its_window(self):
        self.config["herdr-app do"] = {}
        self.reply("hyprctl clients", [
            {"class": "herdr-app", "address": "0x123", "workspace": {"name": "2"}}
        ])
        result = self.run_script("focus-agent.sh", "vps", "default", "vps/t1", "core")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(["herdr-app", "do", "agent.focus", "--terminal", "vps/t1"], self.calls())
        self.assertIn(["hyprctl", "dispatch", "hl.dsp.focus({ window = 'address:0x123' })"], self.calls())
        self.assertFalse(any(call[0] in ("herdr", "ssh", "foot") for call in self.calls()))

    def test_core_focus_supports_previous_gui_binary_name(self):
        (self.bin / "herdr-app").unlink()
        self.env["PATH"] = str(self.bin)
        for name in ("bash", "timeout", "jq"):
            (self.bin / name).symlink_to(shutil.which(name))
        self.config["herdr-gui do"] = {}
        self.reply("hyprctl clients", [])
        result = self.run_script("focus-agent.sh", "", "default", "t1", "core")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(["herdr-gui", "do", "agent.focus", "--terminal", "t1"], self.calls())

    def test_core_focus_starts_closed_gui_and_retries(self):
        self.config["herdr-app do"] = {"needs_start": True}
        self.config["herdr-app "] = {"start": True}
        self.reply("hyprctl clients", [])
        result = self.run_script("focus-agent.sh", "", "default", "t1", "core")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(["setsid", "herdr-app"], self.calls())

    def test_core_focus_failure_does_not_launch_another_running_gui(self):
        self.config["herdr-app status"] = {}
        result = self.run_script("focus-agent.sh", "", "default", "t1", "core")
        self.assertEqual(result.returncode, 1)
        self.assertFalse(any(call[0] == "setsid" for call in self.calls()))

    def test_focus_rejects_invalid_identifiers(self):
        for address in ("--help", "t1;touch /tmp/bad", "../t1", "vps/../../t2"):
            with self.subTest(address=address):
                self.assertEqual(self.run_script("focus-agent.sh", "", "default", address, "core").returncode, 2)
        self.assertFalse(self.calls_path.exists())

    def test_legacy_focus_keeps_original_three_argument_interface(self):
        self.reply("hyprctl clients", [])
        self.config["ps"] = {}
        self.config["herdr"] = {}
        result = self.run_script("focus-agent.sh", "", "default", "tab1:pane2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(["herdr", "agent", "focus", "tab1:pane2"], self.calls())

    def test_reminder_selects_blocked_over_done_and_errors_trigger_blocked(self):
        cases = [
            ([{"address": "t1", "status": "blocked"}], "blocked"),
            ([{"address": "t1", "status": "error"}], "blocked"),
            ([{"address": "t1", "status": "blocked"}, {"address": "t2", "status": "done"}], "blocked"),
            ([{"address": "t1", "status": "error"}, {"address": "t2", "status": "done"}], "blocked"),
            ([{"address": "t1", "status": "working"}, {"address": "t2", "status": "done"}], "done"),
        ]
        for terminals, expected in cases:
            with self.subTest(expected=expected, terminals=terminals):
                self.reply("herdr-core", {"terminals": terminals})
                state = self.state()
                self.assertEqual(state["reminder"]["sound"], expected)

    def test_reminder_stays_silent_for_working_idle_unknown_and_offline(self):
        self.reply("herdr-core", {"terminals": [
            {"address": "t1", "status": "working"},
            {"address": "t2", "status": "idle"},
            {"address": "t3", "status": "new-status"},
        ]})
        state = self.state()
        self.assertIsNone(state["reminder"]["sound"])
        self.assertEqual(state["reminder"]["attention"], {})

        self.config.clear()
        self.config["herdr"] = {"stdout": "not json"}
        offline = self.state()
        self.assertIsNone(offline["reminder"]["sound"])
        self.assertEqual(offline["reminder"]["attention"], {})

    def test_reminder_acknowledgement_silences_pending_until_new_attention_appears(self):
        self.write_terminals({
            "1": {"address": "t1", "status": "done", "status_ms": 1000},
            "2": {"address": "t2", "status": "working", "status_ms": 1500},
        })
        self.reply("herdr-core", {"terminals": [
            {"address": "t1", "status": "done"},
            {"address": "t2", "status": "working"},
        ]})
        first = self.state()
        self.assertEqual(first["reminder"]["sound"], "done")

        # Opening the panel acknowledges the current attention snapshot.
        acked = first["reminder"]["attention"]
        second = self.state("--acknowledged", json.dumps(acked))
        self.assertIsNone(second["reminder"]["sound"])
        self.assertEqual(second["reminder"]["acknowledged"], acked)

        # A second agent finishing triggers a new reminder even though t1 is acknowledged.
        self.write_terminals({
            "1": {"address": "t1", "status": "done", "status_ms": 1000},
            "2": {"address": "t2", "status": "done", "status_ms": 2000},
        })
        self.reply("herdr-core", {"terminals": [
            {"address": "t1", "status": "done"},
            {"address": "t2", "status": "done"},
        ]})
        third = self.state("--acknowledged", json.dumps(acked))
        self.assertEqual(third["reminder"]["sound"], "done")

        # Acknowledge both, then t2 returns to working: shrinking must not re-alert,
        # and t2 must be pruned so a future done state on t2 counts as new.
        acked_both = third["reminder"]["attention"]
        self.write_terminals({
            "1": {"address": "t1", "status": "done", "status_ms": 1000},
            "2": {"address": "t2", "status": "working", "status_ms": 2500},
        })
        self.reply("herdr-core", {"terminals": [
            {"address": "t1", "status": "done"},
            {"address": "t2", "status": "working"},
        ]})
        fourth = self.state("--acknowledged", json.dumps(acked_both))
        self.assertIsNone(fourth["reminder"]["sound"])
        pruned_ack = fourth["reminder"]["acknowledged"]
        self.assertEqual(list(pruned_ack.keys()), list(acked.keys()))

        # t2 finishes again (even without a timestamp): pruned, so it triggers again.
        self.write_terminals({
            "1": {"address": "t1", "status": "done", "status_ms": 1000},
        })
        self.reply("herdr-core", {"terminals": [
            {"address": "t1", "status": "done"},
            {"address": "t2", "status": "done"},
        ]})
        fifth = self.state("--acknowledged", json.dumps(pruned_ack))
        self.assertEqual(fifth["reminder"]["sound"], "done")

    def test_reminder_detects_status_change_timestamp_change_and_survives_missing_timestamp(self):
        self.write_terminals({
            "1": {"address": "t1", "status": "done", "status_ms": 1000},
        })
        self.reply("herdr-core", {"terminals": [{"address": "t1", "status": "done"}]})
        acked = self.state()["reminder"]["attention"]

        # Transiently unreadable terminals.json must not cause a false re-alert.
        (self.state_home / "herdr-core" / "default" / "terminals.json").write_text("{broken")
        missing_ts = self.state("--acknowledged", json.dumps(acked))
        self.assertIsNone(missing_ts["reminder"]["sound"])
        self.assertEqual(missing_ts["reminder"]["acknowledged"], acked)

        # A newer status_ms for the same status (done -> working -> done between polls) is new.
        self.write_terminals({
            "1": {"address": "t1", "status": "done", "status_ms": 4000},
        })
        newer_ts = self.state("--acknowledged", json.dumps(acked))
        self.assertEqual(newer_ts["reminder"]["sound"], "done")

        # Changing from done to blocked is also new and escalates to the blocked sound.
        self.write_terminals({
            "1": {"address": "t1", "status": "blocked", "status_ms": 5000},
        })
        self.reply("herdr-core", {"terminals": [{"address": "t1", "status": "blocked"}]})
        escalated = self.state("--acknowledged", json.dumps(acked))
        self.assertEqual(escalated["reminder"]["sound"], "blocked")

    def test_reminder_acknowledged_blocked_stays_silent_and_new_done_keeps_blocked_sound(self):
        self.write_terminals({
            "1": {"address": "t1", "status": "blocked", "status_ms": 1000},
            "2": {"address": "t2", "status": "working", "status_ms": 1200},
        })
        self.reply("herdr-core", {"terminals": [
            {"address": "t1", "status": "blocked"},
            {"address": "t2", "status": "working"},
        ]})
        acked = self.state()["reminder"]["attention"]
        self.assertIsNone(self.state("--acknowledged", json.dumps(acked))["reminder"]["sound"])

        # New attention appears (t2 done) while t1 is still blocked -> use blocked sound.
        self.write_terminals({
            "1": {"address": "t1", "status": "blocked", "status_ms": 1000},
            "2": {"address": "t2", "status": "done", "status_ms": 2000},
        })
        self.reply("herdr-core", {"terminals": [
            {"address": "t1", "status": "blocked"},
            {"address": "t2", "status": "done"},
        ]})
        after_new = self.state("--acknowledged", json.dumps(acked))
        self.assertEqual(after_new["reminder"]["sound"], "blocked")

    def test_reminder_ignores_malformed_acknowledged_argument(self):
        self.reply("herdr-core", {"terminals": [{"address": "t1", "status": "done"}]})
        for raw in ("not-json", "[]", "null", "42"):
            with self.subTest(raw=raw):
                state = self.state("--acknowledged", raw)
                self.assertEqual(state["reminder"]["sound"], "done")


if __name__ == "__main__":
    unittest.main()
