#!/usr/bin/env python3
"""Tests for bin/cc-slack-post.py: where the channel comes from, the no-channel
exit, the unposted log, the once-a-day notice and the count (I-441), the text
check that stands before every send (I-1296), and its temp folder (I-1310).

Every run is a subprocess with a hand-built environment: a fixture HOME,
CLAUDE_CONFIG_DIR, AUTODEV_HOME and token file, never a copy of os.environ.
Nothing reaches Slack: CC_SLACK_API_URL points at a loopback server this test
owns, and http(s)_proxy point at a closed loopback port, so even a poster that
ignored CC_SLACK_API_URL (official/main does) cannot reach slack.com.
CC_SLACK_GUARD_CONF names a fixture path in every run, so the result never
depends on a text check that the machine under test has set. TMPDIR names a
fixture folder in every run, so it does not depend on a writable /tmp either.
"""
import ast
import datetime
import http.server
import importlib.util
import json
import os
import pwd
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
POSTER = os.path.join(os.path.dirname(HERE), "cc-slack-post.py")
NO_CHANNEL = 78
DEAD = "http://127.0.0.1:9"   # discard port: nothing listens, connect fails fast
NEUTRAL = ("⚠️ A line for you was held back by this machine's text check. "
           "Look at the seat or job that waits for you; the local log has the time.")


class FakeSlack(http.server.BaseHTTPRequestHandler):
    """chat.postMessage stand-in; records each request's body, raw and as JSON."""

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.server.bodies.append(body)
        self.server.hits.append(json.loads(body or b"{}"))
        reply = json.dumps(self.server.reply).encode()
        self.send_response(*self.server.status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)

    def log_message(self, *a):
        pass


def load_poster():
    spec = importlib.util.spec_from_file_location("cc_slack_post", POSTER)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class PosterCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="cc slack 'q\" ")   # spaces and quotes
        self.home = os.path.join(self.tmp, "home")
        self.config = os.path.join(self.tmp, "claude config")
        self.agents = os.path.join(self.tmp, "agents")
        os.makedirs(self.home)
        os.makedirs(self.config)
        self.token = os.path.join(self.tmp, "token")
        with open(self.token, "w") as f:
            f.write("xoxb-test-not-a-real-token\n")
        self.server = http.server.HTTPServer(("127.0.0.1", 0), FakeSlack)
        self.server.hits = []
        self.server.bodies = []
        self.server.status = (200, "OK")
        self.server.reply = {"ok": True, "ts": "1700000000.000100"}
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.api = "http://127.0.0.1:%d/api/chat.postMessage" % self.server.server_port
        self.guard_conf = os.path.join(self.tmp, "guard.conf")   # absent: no check is set
        self.temp = os.path.join(self.tmp, "temp")   # the caller's TMPDIR
        os.mkdir(self.temp)

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        for root, dirs, _ in os.walk(self.tmp):
            for d in dirs:
                try:
                    os.chmod(os.path.join(root, d), 0o755)
                except OSError:
                    pass
        shutil.rmtree(self.tmp, ignore_errors=True)

    def env(self, **extra):
        e = {
            "HOME": self.home,
            "PATH": "/usr/bin:/bin",
            "CLAUDE_CONFIG_DIR": self.config,
            "AUTODEV_HOME": self.agents,
            "CC_SLACK_TOKEN_FILE": self.token,
            "CC_SLACK_API_URL": self.api,
            "CC_SLACK_GUARD_CONF": self.guard_conf,
            "CC_SLACK_CALLER": "poster-test",
            "TMPDIR": self.temp,
            "http_proxy": DEAD, "https_proxy": DEAD,
            "HTTP_PROXY": DEAD, "HTTPS_PROXY": DEAD,
            "no_proxy": "127.0.0.1,localhost", "NO_PROXY": "127.0.0.1,localhost",
        }
        for k, v in extra.items():
            if v is None:
                e.pop(k, None)
            else:
                e[k] = v
        return e

    def run_poster(self, *args, cwd=None, **extra):
        return subprocess.run(
            [sys.executable, POSTER, *args], env=self.env(**extra), cwd=cwd,
            capture_output=True, text=True, timeout=60,
        )

    def write_settings(self, content, config=None):
        path = os.path.join(config or self.config, "settings.json")
        with open(path, "w") as f:
            f.write(content if isinstance(content, str) else json.dumps(content))
        return path

    @property
    def log(self):
        return os.path.join(self.agents, "state", "slack-unposted.jsonl")

    def log_lines(self):
        try:
            with open(self.log) as f:
                return [json.loads(x) for x in f if x.strip()]
        except FileNotFoundError:
            return []

    def assert_no_channel(self, r, why_part=None):
        self.assertEqual(r.returncode, NO_CHANNEL, r.stdout + r.stderr)
        out = r.stdout.strip().splitlines()
        self.assertEqual(len(out), 1, r.stdout)
        self.assertTrue(out[0].startswith("ERR CC_SLACK_CHANNEL is not set"), out[0])
        self.assertIn("env.CC_SLACK_CHANNEL", out[0])
        self.assertIn("settings.json", out[0])
        self.assertNotIn("Traceback", r.stderr)
        if why_part:
            self.assertIn(why_part, out[0])
        self.assertEqual(self.server.hits, [], "no-channel must make no request")


class ChannelSource(PosterCase):
    def test_env_wins_over_settings(self):
        self.write_settings({"env": {"CC_SLACK_CHANNEL": "CFROMSETTINGS"}})
        r = self.run_poster("hello", CC_SLACK_CHANNEL="CFROMENV")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(r.stdout.splitlines(), ["OK", "1700000000.000100"])
        self.assertEqual([h["channel"] for h in self.server.hits], ["CFROMENV"])

    def test_settings_alone(self):
        self.write_settings({"env": {"CC_SLACK_CHANNEL": "CFROMSETTINGS", "OTHER": "x"}})
        r = self.run_poster("hello", CC_SLACK_CHANNEL=None)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual([h["channel"] for h in self.server.hits], ["CFROMSETTINGS"])
        self.assertEqual(self.log_lines(), [])

    def test_default_settings_under_home(self):
        dot = os.path.join(self.home, ".claude")
        os.makedirs(dot)
        self.write_settings({"env": {"CC_SLACK_CHANNEL": "CHOMEDEFAULT"}}, config=dot)
        r = self.run_poster("hello", CLAUDE_CONFIG_DIR=None)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual([h["channel"] for h in self.server.hits], ["CHOMEDEFAULT"])

    def test_empty_env_falls_through_to_settings(self):
        self.write_settings({"env": {"CC_SLACK_CHANNEL": "CFROMSETTINGS"}})
        r = self.run_poster("hello", CC_SLACK_CHANNEL="  ")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual([h["channel"] for h in self.server.hits], ["CFROMSETTINGS"])

    def test_thread_reply_is_broadcast(self):
        r = self.run_poster("hello", "1700000000.000001", CC_SLACK_CHANNEL="CENV")
        self.assertEqual(r.returncode, 0, r.stdout)
        hit = self.server.hits[0]
        self.assertEqual(hit["thread_ts"], "1700000000.000001")
        self.assertIs(hit["reply_broadcast"], True)

    def test_malformed_settings_are_no_channel(self):
        cases = {
            "missing": None,
            "empty": "",
            "whitespace": "  \n",
            "not json": "{not json",
            "list": "[1, 2]",
            "env not object": json.dumps({"env": "CFOO"}),
            "no key": json.dumps({"env": {"OTHER": "x"}}),
            "number": json.dumps({"env": {"CC_SLACK_CHANNEL": 12345}}),
            "null": json.dumps({"env": {"CC_SLACK_CHANNEL": None}}),
            "list value": json.dumps({"env": {"CC_SLACK_CHANNEL": ["C1"]}}),
            "empty value": json.dumps({"env": {"CC_SLACK_CHANNEL": ""}}),
            "bad utf8": b"\xff\xfe{",
            "deep": "[" * 100000 + "]" * 100000,
        }
        for name, content in cases.items():
            with self.subTest(name):
                path = os.path.join(self.config, "settings.json")
                if os.path.exists(path):
                    os.unlink(path)
                if isinstance(content, bytes):
                    with open(path, "wb") as f:
                        f.write(content)
                elif content is not None:
                    self.write_settings(content)
                r = self.run_poster("hello", CC_SLACK_CHANNEL=None)
                self.assert_no_channel(r)

    def test_settings_values_never_echoed(self):
        self.write_settings({"env": {"CC_SLACK_CHANNEL": 7, "SECRET_THING": "sekrit-value-9"}})
        r = self.run_poster("hello", CC_SLACK_CHANNEL=None)
        self.assert_no_channel(r)
        self.assertNotIn("sekrit-value-9", r.stdout + r.stderr)
        with open(self.log) as f:
            self.assertNotIn("sekrit-value-9", f.read())


class PathForms(PosterCase):
    """The input classes for every path the poster reads or writes."""

    def no_channel_with_settings_at(self, make):
        path = os.path.join(self.config, "settings.json")
        make(path)
        r = self.run_poster("hello", CC_SLACK_CHANNEL=None)
        self.assert_no_channel(r)
        return r

    def test_dangling_symlink(self):
        r = self.no_channel_with_settings_at(lambda p: os.symlink(os.path.join(self.tmp, "nowhere"), p))
        self.assertIn("is missing", r.stdout)

    def test_symlink_loop(self):
        def make(p):
            other = os.path.join(self.config, "loop2")
            os.symlink(other, p)
            os.symlink(p, other)
        r = self.no_channel_with_settings_at(make)
        self.assertIn("is unreadable", r.stdout)

    def test_symlink_to_directory(self):
        def make(p):
            d = os.path.join(self.tmp, "a dir")
            os.makedirs(d)
            os.symlink(d, p)
        r = self.no_channel_with_settings_at(make)
        self.assertIn("is unreadable", r.stdout)

    def test_fifo_does_not_hang(self):
        r = self.no_channel_with_settings_at(os.mkfifo)
        self.assertIn("is not a regular file", r.stdout)

    def test_symlink_to_good_file_is_followed(self):
        real = os.path.join(self.tmp, "real settings.json")
        with open(real, "w") as f:
            json.dump({"env": {"CC_SLACK_CHANNEL": "CVIALINK"}}, f)
        os.symlink(real, os.path.join(self.config, "settings.json"))
        r = self.run_poster("hello", CC_SLACK_CHANNEL=None)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual([h["channel"] for h in self.server.hits], ["CVIALINK"])

    def test_unexpanded_tilde(self):
        cfg = os.path.join(self.home, "tilde cfg")
        os.makedirs(cfg)
        self.write_settings({"env": {"CC_SLACK_CHANNEL": "CTILDE"}}, config=cfg)
        r = self.run_poster("hello", CC_SLACK_CHANNEL=None, CLAUDE_CONFIG_DIR="~/tilde cfg",
                            AUTODEV_HOME="~/agents-tilde")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual([h["channel"] for h in self.server.hits], ["CTILDE"])
        os.unlink(os.path.join(cfg, "settings.json"))
        r = self.run_poster("hello", CC_SLACK_CHANNEL=None, CLAUDE_CONFIG_DIR="~/tilde cfg",
                            AUTODEV_HOME="~/agents-tilde")
        self.assertEqual(r.returncode, NO_CHANNEL, r.stdout)
        self.assertTrue(os.path.isfile(os.path.join(self.home, "agents-tilde", "state", "slack-unposted.jsonl")))
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "~")))

    def test_relative_paths(self):
        cwd = os.path.join(self.tmp, "work dir")
        os.makedirs(os.path.join(cwd, "rel cfg"))
        self.write_settings({"env": {"CC_SLACK_CHANNEL": "CREL"}}, config=os.path.join(cwd, "rel cfg"))
        r = self.run_poster("hello", cwd=cwd, CC_SLACK_CHANNEL=None, CLAUDE_CONFIG_DIR="rel cfg")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual([h["channel"] for h in self.server.hits], ["CREL"])
        r = self.run_poster("hello", cwd=cwd, CC_SLACK_CHANNEL=None, CLAUDE_CONFIG_DIR="nope",
                            AUTODEV_HOME="rel agents")
        self.assertEqual(r.returncode, NO_CHANNEL, r.stdout)
        self.assertTrue(os.path.isfile(os.path.join(cwd, "rel agents", "state", "slack-unposted.jsonl")))

    def test_spaces_and_quotes(self):
        cfg = os.path.join(self.tmp, "it's a \"cfg\" dir")
        os.makedirs(cfg)
        self.write_settings({"env": {"CC_SLACK_CHANNEL": "CQUOTED"}}, config=cfg)
        r = self.run_poster("hello", CC_SLACK_CHANNEL=None, CLAUDE_CONFIG_DIR=cfg)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual([h["channel"] for h in self.server.hits], ["CQUOTED"])

    @unittest.skipIf(os.geteuid() == 0, "root reads any directory")
    def test_unreadable_parent(self):
        self.write_settings({"env": {"CC_SLACK_CHANNEL": "CHIDDEN"}})
        os.chmod(self.config, 0)
        r = self.run_poster("hello", CC_SLACK_CHANNEL=None)
        self.assert_no_channel(r, "is unreadable")

    @unittest.skipIf(os.geteuid() == 0, "root writes any directory")
    def test_unwritable_state_still_no_channel_exit(self):
        os.makedirs(os.path.join(self.agents, "state"))
        os.chmod(os.path.join(self.agents, "state"), 0o555)
        r = self.run_poster("hello", CC_SLACK_CHANNEL=None)
        self.assert_no_channel(r, "could not log it")
        n = self.run_poster("--no-channel-notice", "x", CC_SLACK_CHANNEL=None)
        self.assertEqual(n.returncode, 0)
        self.assertTrue(n.stdout.startswith("slack: no channel"), n.stdout)

    def test_glob_characters_are_literal(self):
        r = self.run_poster("hello", CC_SLACK_CHANNEL=None,
                            CLAUDE_CONFIG_DIR=os.path.join(self.tmp, "no*match?[x]"))
        self.assert_no_channel(r, "is missing")
        # A notice caller whose old-marker glob matches nothing still works.
        n = self.run_poster("--no-channel-notice", "fresh*caller")
        self.assertEqual(n.stdout.strip(), "slack: no channel")


class NoChannel(PosterCase):
    def test_exit_err_log_and_no_request(self):
        r = self.run_poster("first-use test message", CC_SLACK_CHANNEL=None)
        self.assert_no_channel(r)
        self.assertIn("not posted, logged to " + self.log, r.stdout)
        lines = self.log_lines()
        self.assertEqual(len(lines), 1)
        rec = lines[0]
        self.assertEqual(rec["reason"], "no-channel")
        self.assertEqual(rec["caller"], "poster-test")
        self.assertEqual(rec["message_len"], len("first-use test message"))
        self.assertRegex(rec["ts"], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
        with open(self.log) as f:
            self.assertNotIn("first-use test message", f.read())

    def test_no_token_read_without_channel(self):
        r = self.run_poster("hello", CC_SLACK_CHANNEL=None, CC_SLACK_TOKEN_FILE=os.path.join(self.tmp, "absent"))
        self.assert_no_channel(r)

    def test_which_channel(self):
        r = self.run_poster("--which-channel", CC_SLACK_CHANNEL=None)
        self.assertEqual(r.returncode, NO_CHANNEL)
        self.assertEqual(self.log_lines(), [], "asking which channel posts nothing and logs nothing")
        self.write_settings({"env": {"CC_SLACK_CHANNEL": "CWHICH"}})
        r = self.run_poster("--which-channel", CC_SLACK_CHANNEL=None)
        self.assertEqual(r.returncode, 0)
        self.assertEqual(r.stdout.strip().split("\t")[0], "CWHICH")
        self.assertEqual(self.server.hits, [])

    def test_importable_resolver(self):
        mod = load_poster()
        self.write_settings({"env": {"CC_SLACK_CHANNEL": "CIMPORT"}})
        self.assertEqual(mod.resolve_channel(self.env(CC_SLACK_CHANNEL=None)),
                         ("CIMPORT", "settings " + os.path.join(self.config, "settings.json")))
        self.assertEqual(mod.resolve_channel(self.env(CC_SLACK_CHANNEL="CE"))[0], "CE")
        ch, why = mod.resolve_channel(self.env(CC_SLACK_CHANNEL=None, CLAUDE_CONFIG_DIR=self.tmp))
        self.assertIsNone(ch)
        self.assertIn("is missing", why)

    def test_usage_is_not_post_failed(self):
        r = self.run_poster(CC_SLACK_CHANNEL=None)
        self.assertEqual(r.returncode, 2)
        self.assertEqual(self.log_lines(), [])

    def test_non_loopback_api_url_refused(self):
        r = self.run_poster("hello", CC_SLACK_CHANNEL="CENV", CC_SLACK_API_URL="http://example.invalid/x")
        self.assertEqual(r.returncode, 2, r.stdout)
        self.assertEqual(self.server.hits, [])


class FailedPost(PosterCase):
    def test_slack_error(self):
        self.server.reply = {"ok": False, "error": "channel_not_found"}
        r = self.run_poster("hello there", CC_SLACK_CHANNEL="CENV")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertEqual(r.stdout.strip(), "ERR channel_not_found")
        lines = self.log_lines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(lines[0]["reason"], "slack-error")
        self.assertEqual(lines[0]["detail"], "channel_not_found")
        self.assertEqual(lines[0]["message_len"], len("hello there"))

    def test_network_error(self):
        r = self.run_poster("hello", CC_SLACK_CHANNEL="CENV", CC_SLACK_API_URL=DEAD + "/api")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertTrue(r.stdout.startswith("ERR request failed"), r.stdout)
        lines = self.log_lines()
        self.assertEqual([rec["reason"] for rec in lines], ["request-failed"])

    def test_token_unreadable(self):
        r = self.run_poster("hello", CC_SLACK_CHANNEL="CENV", CC_SLACK_TOKEN_FILE=os.path.join(self.tmp, "absent"))
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertEqual([rec["reason"] for rec in self.log_lines()], ["token-unreadable"])
        self.assertEqual(self.server.hits, [])


class Notice(PosterCase):
    def notice(self, caller, day):
        return self.run_poster("--no-channel-notice", caller, CC_SLACK_TODAY=day)

    def test_once_per_day_per_caller(self):
        a = self.notice("slack-notify", "2026-11-17")
        b = self.notice("slack-notify", "2026-11-17")
        c = self.notice("slack-ask", "2026-11-17")
        d = self.notice("slack-notify", "2026-11-18")
        for r in (a, b, c, d):
            self.assertEqual(r.returncode, 0)
        self.assertEqual(a.stdout.strip(), "slack: no channel")
        self.assertEqual(b.stdout.strip(), "")
        self.assertEqual(c.stdout.strip(), "slack: no channel")
        self.assertEqual(d.stdout.strip(), "slack: no channel")
        markers = sorted(f for f in os.listdir(os.path.join(self.agents, "state")) if f.startswith("slack-no-channel."))
        self.assertEqual(markers, ["slack-no-channel.slack-ask.2026-11-17",
                                   "slack-no-channel.slack-notify.2026-11-18"])

    def test_late_caller_keeps_newer_marker(self):
        self.assertEqual(self.notice("slack-notify", "2026-11-18").stdout.strip(), "slack: no channel")
        # A caller whose date was read just before midnight runs after it.
        self.assertEqual(self.notice("slack-notify", "2026-11-17").stdout.strip(), "slack: no channel")
        self.assertEqual(self.notice("slack-notify", "2026-11-18").stdout.strip(), "")

    def test_racing_callers_print_one_line(self):
        procs = [subprocess.Popen([sys.executable, POSTER, "--no-channel-notice", "racer"],
                                  env=self.env(CC_SLACK_TODAY="2026-11-17"),
                                  stdout=subprocess.PIPE, text=True) for _ in range(8)]
        outs = [p.communicate(timeout=60)[0] for p in procs]
        self.assertEqual(sum(o.strip() == "slack: no channel" for o in outs), 1, outs)


class Count(PosterCase):
    FIXTURE = [
        {"ts": "2026-11-10T08:00:00Z", "caller": "a", "reason": "no-channel", "message_len": 5, "detail": ""},
        {"ts": "2026-11-16T09:00:00Z", "caller": "a", "reason": "no-channel", "message_len": 5, "detail": ""},
        {"ts": "2026-11-17T07:00:00Z", "caller": "b", "reason": "slack-error", "message_len": 3, "detail": "x"},
        {"ts": "2026-11-17T06:00:00Z", "caller": "c", "reason": "no-channel", "message_len": 1, "detail": ""},
    ]

    def write_log(self, recs, extra=""):
        os.makedirs(os.path.dirname(self.log), exist_ok=True)
        with open(self.log, "w") as f:
            f.write("".join(json.dumps(r) + "\n" for r in recs) + extra)

    def count(self, *args):
        r = self.run_poster("--unposted", *args, "--json")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return json.loads(r.stdout)

    def test_counts_by_reason_and_first_seen(self):
        self.write_log(self.FIXTURE, extra="not json\n\n")
        res = self.count()
        self.assertEqual(res["total"], 4)
        self.assertEqual(res["reasons"]["no-channel"], {"count": 3, "first": "2026-11-10T08:00:00Z"})
        self.assertEqual(res["reasons"]["slack-error"], {"count": 1, "first": "2026-11-17T07:00:00Z"})
        self.assertEqual(res["skipped"], 1)
        res = self.count("--since", "2026-11-16")
        self.assertEqual(res["total"], 3)
        self.assertEqual(res["reasons"]["no-channel"], {"count": 2, "first": "2026-11-16T09:00:00Z"})
        res = self.count("--since", "2026-11-17T06:30:00Z")
        self.assertEqual(res["total"], 1)
        self.assertEqual(list(res["reasons"]), ["slack-error"])

    def test_text_output(self):
        self.write_log(self.FIXTURE)
        r = self.run_poster("--unposted", "--since", "2026-11-16")
        self.assertEqual(r.returncode, 0)
        lines = r.stdout.splitlines()
        self.assertTrue(lines[0].startswith("unposted 3 since 2026-11-16T00:00:00Z"), lines[0])
        self.assertIn("  no-channel 2 first 2026-11-16T09:00:00Z", lines)
        self.assertIn("  slack-error 1 first 2026-11-17T07:00:00Z", lines)

    def test_offset_since_prints_utc(self):
        self.write_log(self.FIXTURE)
        # 08:30+02:00 is 06:30Z: one line is at or after it.
        res = self.count("--since", "2026-11-17T08:30:00+02:00")
        self.assertEqual((res["since"], res["total"]), ("2026-11-17T06:30:00Z", 1))
        r = self.run_poster("--unposted", "--since", "2026-11-17T08:30:00+02:00")
        self.assertTrue(r.stdout.startswith("unposted 1 since 2026-11-17T06:30:00Z —"), r.stdout)

    def test_non_string_ts_is_skipped_not_a_crash(self):
        good = dict(self.FIXTURE[0])
        self.write_log([dict(good, ts=1700000000), dict(good, ts=None), good])
        res = self.count()
        self.assertEqual((res["total"], res["skipped"]), (1, 2))
        r = self.run_poster("--unposted")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("  (2 unreadable line(s) skipped)", r.stdout.splitlines())

    def test_missing_and_empty_log_is_zero(self):
        self.assertEqual(self.count()["total"], 0)
        self.write_log([])
        res = self.count("--since", "2026-01-01")
        self.assertEqual((res["total"], res["reasons"]), (0, {}))

    def test_counts_real_poster_lines(self):
        for _ in range(2):
            self.run_poster("hello", CC_SLACK_CHANNEL=None)
        today = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")
        res = self.count("--since", today)
        self.assertEqual(res["reasons"]["no-channel"]["count"], 2)

    @unittest.skipIf(os.geteuid() == 0, "root reads any file")
    def test_unreadable_log_is_not_zero(self):
        self.write_log(self.FIXTURE)
        os.chmod(self.log, 0)
        r = self.run_poster("--unposted")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertTrue(r.stdout.startswith("ERR cannot read"), r.stdout)

    def test_bad_since(self):
        r = self.run_poster("--unposted", "--since", "last tuesday")
        self.assertEqual(r.returncode, 2)


# Runs the poster in a fresh interpreter through its own main(), with two things
# a plain run cannot give: module constants set for the test (a short time
# limit), and a list of the files opened and the programs started, as Python's
# audit events report them.
DRIVER = """
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("cc_slack_post", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
for name, value in json.loads(sys.argv[2]).items():
    setattr(mod, name, value)
seen = []
STARTS = ("subprocess.Popen", "os.fork", "os.forkpty", "os.exec", "os.posix_spawn", "os.spawn", "os.system")
def hook(event, args):
    if event in STARTS:
        seen.append(["start", event])
    elif event == "open":
        seen.append(["open", str(args[0])])
sys.addaudithook(hook)
code = mod.main(sys.argv[4:])
events = list(seen)
with open(sys.argv[3], "w") as f:
    json.dump(events, f)
sys.exit(code)
"""


class GuardCase(PosterCase):
    """A check program and its setting file, both invented by the test."""

    TEXT = "the quokka report is ready"

    def program(self, body, name="check it", interpreter="/bin/sh"):
        path = os.path.join(self.tmp, name)
        with open(path, "w", encoding="utf-8") as f:
            f.write("#!%s\n%s\n" % (interpreter, body))
        os.chmod(path, 0o755)
        return path

    def python_program(self, body, name="check it"):
        return self.program(body, name, sys.executable + " -I")

    def set_guard(self, content):
        with open(self.guard_conf, "wb") as f:
            f.write(content if isinstance(content, bytes) else content.encode("utf-8"))

    def use(self, path):
        self.set_guard("# this machine's check\n\ncheck %s\n" % path)

    def send(self, *args, **extra):
        extra.setdefault("CC_SLACK_CHANNEL", "CENV")
        return self.run_poster(*(args or (self.TEXT,)), **extra)

    def drive(self, *args, constants=None, **extra):
        extra.setdefault("CC_SLACK_CHANNEL", "CENV")
        out = os.path.join(self.tmp, "events.json")
        r = subprocess.run(
            [sys.executable, "-B", "-c", DRIVER, POSTER, json.dumps(constants or {}), out, *args],
            env=self.env(**extra), capture_output=True, text=True, timeout=60)
        with open(out) as f:
            return r, json.load(f)

    @property
    def held_log(self):
        return os.path.join(self.agents, "state", "slack-held.jsonl")

    def held_lines(self):
        try:
            with open(self.held_log, encoding="utf-8") as f:
                return [json.loads(x) for x in f]
        except FileNotFoundError:
            return []

    def assert_nowhere(self, word, r):
        self.assertNotIn(word, r.stdout + r.stderr)
        for path in (self.log, self.held_log):
            if os.path.exists(path):
                with open(path, encoding="utf-8") as f:
                    self.assertNotIn(word, f.read(), path)
        for body in self.server.bodies:
            self.assertNotIn(word, body.decode("utf-8"))

    def assert_held(self, r, reason, text=None, thread=None):
        """The neutral line went out once in place of the text; all else as ever."""
        text = self.TEXT if text is None else text
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout, "OK\n1700000000.000100\n")
        said = {"hit": "hit", "cannot-judge": "cannot judge"}[reason]
        self.assertEqual(r.stderr, "cc-slack-post: the text check held this text back (%s)\n" % said)
        want = {"channel": "CENV", "text": NEUTRAL}
        if thread:
            want.update(thread_ts=thread, reply_broadcast=True)
        self.assertEqual(self.server.hits, [want])
        rec, = self.held_lines()
        self.assertEqual(sorted(rec), ["caller", "message_len", "reason", "ts"])
        self.assertRegex(rec["ts"], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
        self.assertEqual((rec["caller"], rec["reason"], rec["message_len"]), ("poster-test", reason, len(text)))
        self.assertEqual(os.stat(self.held_log).st_mode & 0o777, 0o600)
        self.assertEqual(self.log_lines(), [])
        self.assert_nowhere(text, r)

    def forget(self):
        """Empty the server and the logs between the subtests of one test."""
        del self.server.hits[:], self.server.bodies[:]
        for path in (self.held_log, self.log):
            if os.path.exists(path):
                os.unlink(path)


class GuardNotSet(GuardCase):
    def test_body_is_as_before_and_no_child_starts(self):
        r, events = self.drive("hello é", constants={})
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "OK\n1700000000.000100\n", ""))
        r2, events2 = self.drive("hello é", "1700000000.000001")
        self.assertEqual((r2.returncode, r2.stderr), (0, ""))
        self.assertEqual(self.server.bodies, [
            b'{"channel": "CENV", "text": "hello \\u00e9"}',
            b'{"channel": "CENV", "text": "hello \\u00e9", '
            b'"thread_ts": "1700000000.000001", "reply_broadcast": true}'])
        self.assertEqual([e for e in events + events2 if e[0] == "start"], [])
        self.assertFalse(os.path.exists(self.held_log))
        # The list does see a child when a check is set, so "none" above says something.
        self.use(self.program("exit 0"))
        _, events = self.drive("hello")
        self.assertEqual([e for e in events if e[0] == "start"], [["start", "subprocess.Popen"]])


class GuardClear(GuardCase):
    def test_same_bytes_reach_program_and_server(self):
        got = os.path.join(self.tmp, "got")
        self.use(self.python_program(
            "import sys\nopen(%r, 'wb').write(sys.stdin.buffer.read())\n"
            "sys.exit(0 if len(sys.argv) == 1 else 3)" % got))
        text = ("🦘 \"double\" 'single' `tick` $HOME \\n\nnext line é " + "x" * 4000)[:4000]
        self.assertEqual(len(text), 4000)
        for thread in (None, "1700000000.000001"):
            with self.subTest(thread=thread):
                self.forget()
                r = self.send(text, *([thread] if thread else []))
                self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "OK\n1700000000.000100\n", ""))
                with open(got, "rb") as f:
                    self.assertEqual(f.read(), text.encode("utf-8"))
                want = {"channel": "CENV", "text": text}
                if thread:
                    want.update(thread_ts=thread, reply_broadcast=True)
                self.assertEqual(self.server.bodies, [json.dumps(want).encode("utf-8")])
                self.assertFalse(os.path.exists(self.held_log))

    def test_program_that_reads_nothing_does_not_hang(self):
        self.use(self.program("exit 0"))
        text = "y" * 120000   # more than a pipe holds
        r = self.send(text)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual([h["text"] for h in self.server.hits], [text])
        self.use(self.program("exit 1"))
        self.forget()
        self.assert_held(self.send(text), "hit", text=text)


class GuardHolds(GuardCase):
    def test_hit(self):
        self.use(self.program("if grep -q quokka; then exit 1; fi; exit 0"))
        for thread in (None, "1700000000.000001"):
            with self.subTest(thread=thread):
                self.forget()
                r = self.send(self.TEXT, *([thread] if thread else []))
                self.assert_held(r, "hit", thread=thread)
                self.assert_nowhere("quokka", r)
        self.forget()
        r = self.send("the wombat report is ready")
        self.assertEqual((r.returncode, r.stderr), (0, ""))
        self.assertEqual([h["text"] for h in self.server.hits], ["the wombat report is ready"])

    def test_program_that_cannot_judge(self):
        folder = os.path.join(self.tmp, "a folder")
        os.makedirs(folder)
        plain = self.program("exit 0", name="not executable")
        os.chmod(plain, 0o644)
        no_interpreter = self.program("exit 0", name="no interpreter", interpreter="/nonexistent/sh")
        no_format = os.path.join(self.tmp, "no format")
        with open(no_format, "w") as f:
            f.write("exit 0\n")
        os.chmod(no_format, 0o755)
        cases = {
            "exit 2": self.program("cat >/dev/null; exit 2", name="exit 2"),
            "exit 127": self.program("exit 127", name="exit 127"),
            "exit 255": self.program("exit 255", name="exit 255"),
            "signal": self.program("kill -TERM $$", name="signal"),
            "signal 1": self.program("kill -HUP $$", name="signal 1"),
            "not executable": plain,
            "no interpreter": no_interpreter,
            "no format": no_format,
            "missing": os.path.join(self.tmp, "missing"),
            "folder": folder,
            "a megabyte": self.python_program(
                "import os, sys\nfor _ in range(16):\n"
                "    os.write(1, b'z' * 65536); os.write(2, b'z' * 65536)\nsys.exit(3)", name="a megabyte"),
        }
        for name, path in cases.items():
            with self.subTest(name):
                self.forget()
                self.use(path)
                start = time.monotonic()
                self.assert_held(self.send(), "cannot-judge")
                self.assertLess(time.monotonic() - start, 8)

    def test_no_answer_in_time_kills_program_and_children(self):
        # The program and its child hold a FIFO open for writing. The reader
        # sees its end only when both are gone, so no process table is read.
        fifo = os.path.join(self.tmp, "alive")
        os.mkfifo(fifo)
        self.use(self.program("exec 9>'%s'\necho up >&9\nsleep 300 &\nwait" % fifo.replace("'", "'\\''")))
        fd = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
        try:
            start = time.monotonic()
            r, _ = self.drive(self.TEXT, constants={"GUARD_TIMEOUT": 1.0})
            took = time.monotonic() - start
            self.assert_held(r, "cannot-judge")
            self.assertGreaterEqual(took, 1.0)
            self.assertLess(took, 8, "the short limit did not apply")
            self.assertEqual(os.read(fd, 100), b"up\n", "the program never started")
            end = time.monotonic() + 5
            while True:
                try:
                    left = os.read(fd, 100) != b""
                except BlockingIOError:
                    left = True
                if not left or time.monotonic() > end:
                    break
                time.sleep(0.05)
            self.assertFalse(left, "the program or its child still runs")
        finally:
            os.close(fd)

    def test_limit_is_ten_seconds(self):
        self.assertEqual(getattr(load_poster(), "GUARD_TIMEOUT", None), 10)

    def test_output_of_the_program_goes_nowhere(self):
        for code, reason in ((1, "hit"), (5, "cannot-judge")):
            with self.subTest(reason):
                self.forget()
                self.use(self.python_program(
                    "import sys\nt = sys.stdin.read()\nprint(t, flush=True)\n"
                    "print(t, file=sys.stderr, flush=True)\nsys.exit(%d)" % code))
                r = self.send()
                self.assert_held(r, reason)
                self.assert_nowhere("quokka", r)

    def test_ignored_child_signal_is_not_clear(self):
        # A caller that ignores SIGCHLD hands that down; the exit status of a
        # child is then lost, and Python reads a lost status as 0.
        self.use(self.program("exit 1"))
        r = subprocess.run([sys.executable, POSTER, self.TEXT], env=self.env(CC_SLACK_CHANNEL="CENV"),
                           capture_output=True, text=True, timeout=60,
                           preexec_fn=lambda: signal.signal(signal.SIGCHLD, signal.SIG_IGN))
        self.assert_held(r, "hit")

    def test_program_does_not_get_the_callers_environment(self):
        got = os.path.join(self.tmp, "names")
        self.use(self.python_program(
            "import json, os\njson.dump([sorted(os.environ), os.environ.get('HOME'), os.getcwd()],"
            " open(%r, 'w'))" % got))
        r = self.send(QUOKKA_LIST="/dev/null")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(os.path.exists(got), "the program did not run")
        with open(got) as f:
            names, home, cwd = json.load(f)
        self.assertEqual(names, ["HOME", "LANG", "PATH", "TMPDIR"])
        self.assertEqual(home, pwd.getpwuid(os.getuid()).pw_dir)
        self.assertEqual(cwd, "/")

    def test_text_that_is_not_utf8_is_held(self):
        self.use(self.program("exit 0"))
        r = subprocess.run([sys.executable.encode(), POSTER.encode(), b"quokka \xff"],
                           env=self.env(CC_SLACK_CHANNEL="CENV", PYTHONUTF8="1"),
                           capture_output=True, text=True, timeout=60)
        self.assert_held(r, "cannot-judge", text="quokka ?")

    def test_a_thread_that_is_no_slack_time_is_held(self):
        # An unquoted text puts its second word in the thread's place.
        self.use(self.program("exit 0"))
        r = self.send("koala", "quokka")
        self.assert_held(r, "cannot-judge", text="koala")
        self.assert_nowhere("quokka", r)


class GuardSetting(GuardCase):
    def broken_forms(self):
        good = self.program("exit 0")
        return {
            "empty": "",
            "only comments": "# check %s\n\n  # more\n" % good,
            "two check lines": "check %s\ncheck %s\n" % (good, good),
            "unknown word": "check %s\nquokka yes\n" % good,
            "word with a tail": "checker %s\n" % good,
            "relative path": "check bin/quokka\n",
            "tilde path": "check ~/quokka\n",
            "no path": "check\n",
            "not utf-8": b"check /quokka/\xff\n",
        }

    def test_broken_forms_are_held(self):
        for name, content in self.broken_forms().items():
            with self.subTest(name):
                self.forget()
                self.set_guard(content)
                self.assert_held(self.send(), "cannot-judge")

    def test_nul_in_path_is_held(self):
        self.set_guard(b"check /quokka\0/x\n")
        self.assert_held(self.send(), "cannot-judge")

    @unittest.skipIf(os.geteuid() == 0, "root reads any file")
    def test_unreadable_is_held(self):
        self.use(self.program("exit 0"))
        os.chmod(self.guard_conf, 0)
        self.assert_held(self.send(), "cannot-judge")

    def test_other_things_in_its_place_are_held(self):
        def loop(p):
            os.symlink(p, p)
        makers = {
            "folder": os.mkdir,
            "fifo": os.mkfifo,
            "link to nothing": lambda p: os.symlink(os.path.join(self.tmp, "nowhere"), p),
            "link loop": loop,
        }
        for name, make in makers.items():
            with self.subTest(name):
                self.forget()
                make(self.guard_conf)
                try:
                    self.assert_held(self.send(), "cannot-judge")
                finally:
                    (os.rmdir if name == "folder" else os.unlink)(self.guard_conf)

    def test_folder_that_links_to_nothing_is_held(self):
        link = os.path.join(self.tmp, "cc-slack")
        os.symlink(os.path.join(self.tmp, "nowhere"), link)
        self.assert_held(self.send(CC_SLACK_GUARD_CONF=os.path.join(link, "guard.conf")), "cannot-judge")

    def test_link_and_spaces_are_followed(self):
        real = os.path.join(self.tmp, "real guard")
        with open(real, "w") as f:
            f.write("   \r\n  # note\n\tcheck \t %s  \r\n" % self.program("exit 1"))
        os.symlink(real, self.guard_conf)
        self.assert_held(self.send(), "hit")

    def test_no_caller_can_move_the_setting_file(self):
        mod = load_poster()
        self.assertTrue(hasattr(mod, "guard_conf_path"), "no function picks the path")
        real = os.path.join(pwd.getpwuid(os.getuid()).pw_dir, ".config", "cc-slack", "guard.conf")
        for api in (None, "", "https://slack.com/api/chat.postMessage", "http://example.invalid/x",
                    "http://127.0.0.1.example.invalid/", "http://127.0.0.1@example.invalid/"):
            with self.subTest(api=api):
                env = self.env(CC_SLACK_API_URL=api, XDG_CONFIG_HOME=self.tmp)
                self.assertEqual(mod.guard_conf_path(env), real)
        self.assertEqual(mod.guard_conf_path(self.env()), self.guard_conf)
        self.assertEqual(mod.guard_conf_path(self.env(CC_SLACK_GUARD_CONF=None)), real)
        self.assertEqual(mod.guard_conf_path(self.env(CC_SLACK_GUARD_CONF="")), real)


class LoopbackStaysHere(GuardCase):
    def test_no_proxy_carries_a_loopback_post_away(self):
        # CC_SLACK_GUARD_CONF counts with a loopback URL, so such a post must
        # reach that address and nothing else.
        proxy = self.api.rsplit("/api", 1)[0]
        r = self.send(CC_SLACK_API_URL=DEAD + "/api", http_proxy=proxy, HTTP_PROXY=proxy,
                      no_proxy=None, NO_PROXY=None)
        self.assertEqual(self.server.hits, [])
        self.assertEqual(r.returncode, 1, r.stdout)


class GuardAndFailures(GuardCase):
    """Exit codes and ERR lines are those of a poster with no check set."""

    def setUp(self):
        super().setUp()
        self.use(self.program("if grep -q quokka; then exit 1; fi; exit 0"))

    def test_server_refuses_the_neutral_line(self):
        self.server.reply = {"ok": False, "error": "channel_not_found"}
        r = self.send()
        self.assertEqual((r.returncode, r.stdout), (1, "ERR channel_not_found\n"))
        self.assertEqual(r.stderr, "cc-slack-post: the text check held this text back (hit)\n")
        self.assertEqual([h["text"] for h in self.server.hits], [NEUTRAL], "no second try with the text")
        rec, = self.log_lines()
        self.assertEqual((rec["reason"], rec["detail"], rec["message_len"]),
                         ("slack-error", "channel_not_found", len(self.TEXT)))
        self.assertEqual(len(self.held_lines()), 1)
        self.assert_nowhere("quokka", r)

    def test_network_error(self):
        r = self.send(CC_SLACK_API_URL=DEAD + "/api")
        self.assertEqual(r.returncode, 1)
        self.assertTrue(r.stdout.startswith("ERR request failed: "), r.stdout)
        self.assertEqual([x["reason"] for x in self.log_lines()], ["request-failed"])
        self.assertEqual([x["reason"] for x in self.held_lines()], ["hit"])
        self.assert_nowhere("quokka", r)

    def test_nothing_to_send_with_no_token_or_channel(self):
        absent = os.path.join(self.tmp, "absent")
        r = self.send(CC_SLACK_TOKEN_FILE=absent)
        self.assertEqual(r.returncode, 1)
        self.assertTrue(r.stdout.startswith("ERR cannot read token file " + absent), r.stdout)
        self.assertEqual([x["reason"] for x in self.log_lines()], ["token-unreadable"])
        self.assert_nowhere("quokka", r)
        self.forget()
        r = self.send(CC_SLACK_CHANNEL=None)
        self.assert_no_channel(r, "is missing")
        self.assertEqual([x["reason"] for x in self.log_lines()], ["no-channel"])
        self.assert_nowhere("quokka", r)

    def test_merged_streams_keep_the_poster_lines_first(self):
        # autodev's sender reads both streams as one and takes the first line.
        for reply, first in (({"ok": True, "ts": "1700000000.000100"}, "OK"),
                             ({"ok": False, "error": "channel_not_found"}, "ERR channel_not_found")):
            with self.subTest(first):
                self.server.reply = reply
                r = subprocess.run([sys.executable, POSTER, self.TEXT], env=self.env(CC_SLACK_CHANNEL="CENV"),
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=60)
                lines = r.stdout.splitlines()
                self.assertEqual(lines[0], first)
                self.assertEqual(lines[-1], "cc-slack-post: the text check held this text back (hit)")

    def test_no_standard_error_changes_nothing(self):
        for name, redirect in (("closed", "2>&-"), ("full", "2>/dev/full")):
            with self.subTest(name):
                self.forget()
                r = subprocess.run(["/bin/sh", "-c", 'exec "$0" "$@" ' + redirect, sys.executable, POSTER, self.TEXT],
                                   env=self.env(CC_SLACK_CHANNEL="CENV"), capture_output=True, text=True, timeout=60)
                self.assertEqual((r.returncode, r.stdout), (0, "OK\n1700000000.000100\n"))
                self.assertEqual([h["text"] for h in self.server.hits], [NEUTRAL])

    @unittest.skipIf(os.geteuid() == 0, "root writes any directory")
    def test_record_folder_that_cannot_be_written(self):
        state = os.path.join(self.agents, "state")
        os.makedirs(state)
        os.chmod(state, 0o555)
        r = self.send()
        self.assertEqual((r.returncode, r.stdout), (0, "OK\n1700000000.000100\n"))
        self.assertEqual(r.stderr, "cc-slack-post: the text check held this text back (hit)\n")
        self.assertEqual([h["text"] for h in self.server.hits], [NEUTRAL])

    def test_fifo_in_the_records_place_does_not_hang(self):
        os.makedirs(os.path.dirname(self.held_log))
        os.mkfifo(self.held_log)
        r = self.send()
        self.assertEqual((r.returncode, r.stdout), (0, "OK\n1700000000.000100\n"))
        self.assertEqual([h["text"] for h in self.server.hits], [NEUTRAL])

    def test_two_posters_at_once_write_two_whole_lines(self):
        procs = [subprocess.Popen([sys.executable, POSTER, self.TEXT + "!" * n],
                                  env=self.env(CC_SLACK_CHANNEL="CENV"), stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True) for n in (1, 2)]
        for p in procs:
            out, err = p.communicate(timeout=60)
            self.assertEqual((p.returncode, out), (0, "OK\n1700000000.000100\n"), err)
        with open(self.held_log) as f:
            raw = f.read()
        self.assertTrue(raw.endswith("}\n"))
        self.assertEqual(sorted(json.loads(x)["message_len"] for x in raw.splitlines()),
                         [len(self.TEXT) + 1, len(self.TEXT) + 2])


class NoTextInUnpostedLog(GuardCase):
    """A server that answers with the text must not put it in the log."""

    def test_slack_error_that_echoes(self):
        for text, error in (("the quokka report", "bad text: the quokka report"),
                            ("quokka", "quokka"), ("a quokka here", "quokka"), ("Quokka", "bad_quokka"), ("quokka", ["quokka"])):
            with self.subTest(error=error):
                self.forget()
                self.server.reply = {"ok": False, "error": error}
                r = self.send(text)
                self.assertEqual((r.returncode, r.stdout), (1, "ERR %s\n" % (error,)))
                rec, = self.log_lines()
                self.assertEqual(rec["reason"], "slack-error")
                self.assertNotIn("quokka", json.dumps(rec))

    def test_http_error_that_echoes(self):
        self.server.status = (500, "no quokka here")
        r = self.send("quokka")
        self.assertEqual((r.returncode, r.stdout), (1, "ERR request failed: HTTP Error 500: no quokka here\n"))
        rec, = self.log_lines()
        self.assertEqual((rec["reason"], rec["detail"]),
                         ("request-failed", "request failed: HTTP Error 500: Internal Server Error"))


class GuardStatus(GuardCase):
    def status(self, **constants):
        r, events = self.drive("--guard-status", constants=constants)
        self.assertEqual(self.server.hits, [], "a look sends nothing")
        self.assertNotIn(["open", self.token], events, "a look reads no token")
        self.assertEqual((self.log_lines(), self.held_lines()), ([], []))
        self.assertEqual(r.stderr, "")
        return r.returncode, r.stdout

    def test_none(self):
        self.assertEqual(self.status(), (0, "guard: none\n"))
        # The token file does show in the list when a line is posted.
        _, events = self.drive("hello")
        self.assertIn(["open", self.token], events)

    def test_set(self):
        got = os.path.join(self.tmp, "got")
        self.use(self.python_program("import sys\nopen(%r, 'w').write(sys.stdin.read())" % got))
        self.assertEqual(self.status(), (0, "guard: set\n"))
        with open(got) as f:
            self.assertEqual(f.read(), "guard status")

    def test_broken_setting(self):
        good = self.program("exit 0")
        cases = {
            "it has no check line": "# nothing\n",
            "it has two check lines": "check %s\ncheck %s\n" % (good, good),
            "it has an unknown word": "quokka %s\n" % good,
            "the path is not absolute": "check bin/quokka\n",
            "it cannot be read": b"check /quokka/\xff\n",
        }
        for why, content in cases.items():
            with self.subTest(why):
                self.set_guard(content)
                self.assertEqual(self.status(), (1, "guard: broken (%s)\n" % why))

    def test_broken_program(self):
        for body, why in (("exit 1", "the program calls a harmless text a hit"),
                          ("exit 2", "the program cannot judge a harmless text"),
                          ("sleep 300", "the program cannot judge a harmless text")):
            with self.subTest(body):
                self.use(self.program(body))
                self.assertEqual(self.status(GUARD_TIMEOUT=1.0), (1, "guard: broken (%s)\n" % why))


class GuardTempFolder(GuardCase):
    """The one folder that the poster makes for the check program."""

    def record_program(self, body=""):
        """A program that writes what it sees of its folder to self.seen, then runs `body`."""
        self.seen = os.path.join(self.tmp, "seen")
        if os.path.exists(self.seen):
            os.unlink(self.seen)
        self.use(self.python_program(
            "import json, os, stat, sys, time\n"
            "folder = os.environ.get('TMPDIR', '')\n"
            "st = os.lstat(folder) if folder else None\n"
            "with open(%r, 'w') as f:\n"
            "    json.dump({'folder': folder, 'names': sorted(os.environ),\n"
            "               'is_dir': bool(st) and stat.S_ISDIR(st.st_mode), 'mode': st and st.st_mode & 0o777,\n"
            "               'uid': st and st.st_uid, 'inside': os.listdir(folder) if folder else None}, f)\n"
            "%s\n" % (self.seen, body)))

    def what_it_saw(self, parent=None):
        with open(self.seen) as f:
            seen = json.load(f)
        self.assertEqual(os.path.dirname(seen["folder"]), parent or self.temp)
        return seen

    def assert_sent(self, r, text=None):
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "OK\n1700000000.000100\n", ""))
        self.assertEqual([h["text"] for h in self.server.hits], [text or self.TEXT])
        self.assertEqual(self.held_lines(), [])

    def test_a_folder_of_its_own(self):
        self.record_program()
        folders = set()
        for _ in range(2):
            self.forget()
            self.assert_sent(self.send())
            seen = self.what_it_saw()
            self.assertEqual((seen["is_dir"], seen["mode"], seen["uid"], seen["inside"]),
                             (True, 0o700, os.getuid(), []))
            folders.add(seen["folder"])
        self.assertEqual(len(folders), 2, "each call has a new folder")

    def test_no_other_variable_of_the_caller(self):
        self.record_program()
        other = os.path.join(self.tmp, "other")
        os.mkdir(other)
        # The loader names a library that it cannot find on standard error; that is not the poster's line.
        r = self.send(TMP=other, TEMP=other, PYTHONPATH=other, LD_PRELOAD="/nonexistent/quokka.so")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual([h["text"] for h in self.server.hits], [self.TEXT])
        self.assertEqual(self.what_it_saw()["names"], ["HOME", "LANG", "PATH", "TMPDIR"])

    def test_the_folder_is_gone_after(self):
        outside = os.path.join(self.tmp, "outside")
        os.mkdir(outside)
        with open(os.path.join(outside, "wombat"), "w") as f:
            f.write("stays")
        os.chmod(outside, 0o755)
        files = ("os.makedirs(folder + '/sub/deeper')\n"
                 "for p in ('/a', '/sub/b', '/sub/deeper/c'):\n"
                 "    open(folder + p, 'w').write(sys.stdin.read() or 'quokka')\n")
        links = "os.symlink(%r, folder + '/file'); os.symlink(%r, folder + '/dir')\n" % (
            os.path.join(outside, "wombat"), outside)
        cases = {
            "clear": ("", None),
            "hit": ("sys.exit(1)", "hit"),
            "exit 2": ("sys.exit(2)", "cannot-judge"),
            "signal": (files + "os.kill(os.getpid(), 9)", "cannot-judge"),
            "time limit": (files + "time.sleep(300)", "cannot-judge"),
            "files and a sub-folder": (files, None),
            "a locked sub-folder": (files + "os.chmod(folder + '/sub', 0)", None),
            "the folder itself locked": (files + "os.chmod(folder, 0)", None),
            "links to a file and a folder outside": (links, None),
            "a locked sub-folder with links": (
                files + links.replace("folder + '", "folder + '/sub") + "os.chmod(folder + '/sub', 0)", None),
            "a link in the folder's place": ("os.rmdir(folder); os.symlink(%r, folder)" % outside, None),
            "a file in the folder's place": ("os.rmdir(folder); open(folder, 'w').close()", None),
            "nothing in the folder's place": ("os.rmdir(folder)", None),
        }
        for name, (body, held) in cases.items():
            with self.subTest(name):
                self.forget()
                self.record_program(body)
                r, _ = self.drive(self.TEXT, constants={"GUARD_TIMEOUT": 4.0 if name == "time limit" else 10})
                if held:
                    self.assert_held(r, held)
                else:
                    self.assert_sent(r)
                self.assertTrue(self.what_it_saw()["is_dir"])
                self.assertEqual(os.listdir(self.temp), [])
                with open(os.path.join(outside, "wombat")) as f:
                    self.assertEqual(f.read(), "stays")
                self.assertEqual(os.stat(outside).st_mode & 0o777, 0o755)

    def test_a_program_that_loses_its_folder_cannot_judge(self):
        self.record_program("import shutil, tempfile\nshutil.rmtree(folder)\n"
                            "try:\n    tempfile.mkstemp(dir=folder)\nexcept OSError:\n    sys.exit(2)")
        self.assert_held(self.send(), "cannot-judge")
        self.what_it_saw()

    @unittest.skipIf(os.geteuid() == 0, "root writes any directory")
    def test_a_removal_that_fails_changes_nothing(self):
        for code, held in ((0, None), (1, "hit")):
            with self.subTest(code=code):
                self.forget()
                self.record_program("os.chmod(%r, 0o555)\nsys.exit(%d)" % (self.temp, code))
                try:
                    r = self.send()
                finally:
                    os.chmod(self.temp, 0o755)
                if held:
                    self.assert_held(r, held)
                else:
                    self.assert_sent(r)
                self.assertEqual(os.listdir(self.temp), [os.path.basename(self.what_it_saw()["folder"])])
                os.rmdir(self.what_it_saw()["folder"])

    def test_the_default_parents_come_after_the_callers(self):
        blocked = os.path.join(self.tmp, "blocked")
        with open(blocked, "w"):
            pass
        spare = os.path.join(self.tmp, "spare")
        os.mkdir(spare)
        constants = {"DEFAULT_TEMP_PARENTS": [blocked, spare]}
        for name, value, parent in (("caller's", self.temp, self.temp), ("caller's, with a slash", self.temp + "/", self.temp),
                                    ("none", None, spare), ("empty", "", spare), ("a file", blocked, spare),
                                    ("absent", os.path.join(self.tmp, "absent"), spare)):
            with self.subTest(name):
                self.forget()
                self.record_program()
                r, _ = self.drive(self.TEXT, constants=constants, TMPDIR=value)
                self.assert_sent(r)
                self.what_it_saw(parent)
                self.assertEqual((os.listdir(self.temp), os.listdir(spare)), ([], []))

    def test_only_a_private_folder_is_used(self):
        # mkdtemp cannot be made to go wrong from outside, so its answer is replaced here.
        mod = load_poster()
        self.assertTrue(hasattr(mod, "_make_check_folder"), "no function makes the folder")
        good, link, wide, plain = (os.path.join(self.tmp, n) for n in ("good", "link", "wide", "plain"))
        os.mkdir(good, 0o700)
        os.symlink(good, link)
        os.mkdir(wide)
        os.chmod(wide, 0o755)
        with open(plain, "w"):
            pass
        env = {"TMPDIR": self.temp}
        with mock.patch.object(mod, "DEFAULT_TEMP_PARENTS", ()):
            for path, want in ((good, good), (link, None), (wide, None), (plain, None),
                               (os.path.join(self.tmp, "absent"), None)):
                with self.subTest(os.path.basename(path)), \
                        mock.patch.object(mod.tempfile, "mkdtemp", return_value=path):
                    self.assertEqual(mod._make_check_folder(env), want)
            self.assertTrue(os.path.isdir(good) and os.path.islink(link) and os.path.exists(plain))
            with mock.patch.object(mod.tempfile, "mkdtemp", return_value=good), \
                    mock.patch.object(mod.os, "getuid", return_value=os.getuid() + 1):
                self.assertIsNone(mod._make_check_folder(env), "another user's folder")

    def test_no_check_needs_no_folder(self):
        r, _ = self.drive(self.TEXT, constants={"DEFAULT_TEMP_PARENTS": []}, TMPDIR=None)
        self.assert_sent(r)


# A check program that needs a temp file: it writes the text there and reads it back.
NEEDS_TEMP_FILE = """
import os, sys, tempfile
%s
try:
    fd, path = tempfile.mkstemp()
    with os.fdopen(fd, "wb") as f:
        f.write(sys.stdin.buffer.read())
    with open(path, "rb") as f:
        text = f.read()
except OSError:
    sys.exit(2)
sys.exit(1 if b"quokka" in text else 0)
"""


class BoxCases:
    """One folder can be written, self.scratch; the default temp folders cannot.
    The two classes below say how. run_box() runs the poster there."""

    CLEAN = "the wombat report is ready"
    NO_FOLDER = "guard: broken (no temp folder can be made for the program)\n"
    program_line = ""

    def setUp(self):
        super().setUp()
        self.scratch = os.path.join(self.tmp, "scratch")
        os.mkdir(self.scratch)
        self.agents = os.path.join(self.scratch, "agents")   # the held log must have a place
        self.use(self.python_program(NEEDS_TEMP_FILE % self.program_line))

    def assert_only_logs_left(self):
        self.assertLessEqual(set(os.listdir(self.scratch)), {"agents"})

    def test_harmless_text_goes_out(self):
        r = self.run_box(self.CLEAN, TMPDIR=self.scratch)
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "OK\n1700000000.000100\n", ""))
        self.assertEqual([h["text"] for h in self.server.hits], [self.CLEAN])
        self.assertEqual(self.held_lines(), [])
        self.assert_only_logs_left()

    def test_word_is_a_hit(self):
        r = self.run_box(self.TEXT, TMPDIR=self.scratch)
        self.assert_held(r, "hit")
        self.assert_nowhere("quokka", r)
        self.assert_only_logs_left()

    def test_status_is_set(self):
        r = self.run_box("--guard-status", TMPDIR=self.scratch)
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "guard: set\n", ""))
        self.assertEqual((self.server.hits, self.held_lines()), ([], []))
        self.assert_only_logs_left()

    def test_no_folder_that_can_be_used(self):
        plain = os.path.join(self.tmp, "plain")
        with open(plain, "w"):
            pass
        link = os.path.join(self.tmp, "link")
        os.symlink(self.scratch, link)
        cases = {
            "none": {"TMPDIR": None},
            "none, but TMP and TEMP": {"TMPDIR": None, "TMP": self.scratch, "TEMP": self.scratch},
            "none, in a folder that can be written": {"TMPDIR": None, "cwd": self.scratch},
            "empty": {"TMPDIR": ""},
            "not a folder": {"TMPDIR": plain},
            "relative": {"TMPDIR": "scratch"},
            "a link": {"TMPDIR": link},
            "a link with a slash": {"TMPDIR": link + "/"},
        }
        for name, extra in cases.items():
            with self.subTest(name):
                self.forget()
                extra.setdefault("cwd", self.tmp)
                r = self.run_box("--guard-status", **extra)
                self.assertEqual((r.returncode, r.stdout, r.stderr), (1, self.NO_FOLDER, ""))
                self.assertEqual(self.held_lines(), [])
                self.assert_held(self.run_box(self.CLEAN, **extra), "cannot-judge", text=self.CLEAN)
                self.assert_only_logs_left()


class InBwrapBox(BoxCases, GuardCase):
    """A real box: the whole file system is read-only, but for self.scratch."""

    BOX = ["bwrap", "--ro-bind", "/", "/", "--dev", "/dev", "--die-with-parent"]

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        try:
            r = subprocess.run([*cls.BOX, "true"], capture_output=True, text=True, timeout=60)
            why = r.stderr.strip().split("\n")[0] or "exit %d" % r.returncode
        except (OSError, subprocess.TimeoutExpired) as e:
            r, why = None, type(e).__name__
        if r is None or r.returncode:
            raise unittest.SkipTest("bwrap cannot start a box here (%s); InStubBox runs the same cases" % why)

    def run_box(self, *args, cwd=None, **extra):
        extra.setdefault("CC_SLACK_CHANNEL", "CENV")
        return subprocess.run(
            [*self.BOX, "--bind", self.scratch, self.scratch, "--chdir", cwd or self.tmp, "--",
             sys.executable, "-B", POSTER, *args],
            env=self.env(**extra), capture_output=True, text=True, timeout=60)

    def test_the_box_is_a_box(self):
        script = ("import sys, tempfile\nfor d in sys.argv[1:]:\n    try:\n        tempfile.mkdtemp(dir=d)\n"
                  "        print('yes')\n    except OSError:\n        print('no')\n")
        r = subprocess.run([*self.BOX, "--bind", self.scratch, self.scratch, "--", sys.executable, "-c", script,
                            "/tmp", "/var/tmp", self.tmp, self.scratch], capture_output=True, text=True, timeout=60)
        self.assertEqual(r.stdout.split(), ["no", "no", "no", "yes"], r.stderr)


class InStubBox(BoxCases, GuardCase):
    """The same cases with no box: a plain file stands in the place of each
    default temp folder, for the poster (its list) and for the program
    (tempfile.tempdir), so neither can write there. It runs on every machine."""

    def setUp(self):
        self.program_line = "tempfile.tempdir = os.environ.get('TMPDIR') or '/dev/null'"
        super().setUp()

    def run_box(self, *args, cwd=None, **extra):
        old = os.getcwd()
        os.chdir(cwd or self.tmp)
        try:
            return self.drive(*args, constants={"DEFAULT_TEMP_PARENTS": ["/dev/null"]}, **extra)[0]
        finally:
            os.chdir(old)


class OneSendPath(unittest.TestCase):
    """Read the source: one place sends, and the check stands before it."""

    def test_source(self):
        with open(POSTER, encoding="utf-8") as f:
            tree = ast.parse(f.read())
        funcs = [n for n in tree.body if isinstance(n, ast.FunctionDef)]

        def calls(node, name):
            return [c for c in ast.walk(node) if isinstance(c, ast.Call) and
                    getattr(c.func, "attr", getattr(c.func, "id", None)) == name]
        self.assertEqual(calls(tree, "urlopen"), [])
        self.assertEqual(len(calls(tree, "build_opener")), 1)
        self.assertEqual([f.name for f in funcs if calls(f, "build_opener")], ["_send"])
        self.assertEqual([f.name for f in funcs if calls(f, "_send")], ["post"])
        post = next(f for f in funcs if f.name == "post")
        send, = calls(post, "_send")
        check, = calls(post, "check_text")
        self.assertLess(check.lineno, send.lineno)
        # The check is a plain statement of post(), not one under a condition.
        self.assertTrue(any(isinstance(s, ast.Assign) and s.value is check for s in post.body))
        names = {a.name for n in ast.walk(tree) if isinstance(n, ast.Import) for a in n.names}
        names |= {n.module for n in ast.walk(tree) if isinstance(n, ast.ImportFrom)}
        self.assertEqual({n for n in names if n.split(".")[0] in
                          ("urllib", "http", "socket", "ssl", "asyncio", "requests", "ftplib", "smtplib")},
                         {"urllib.error", "urllib.parse", "urllib.request", "http"})


if __name__ == "__main__":
    unittest.main()
