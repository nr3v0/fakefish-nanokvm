#!/usr/bin/env python3
"""Runs dcctl against a pretend DC module on a pseudo-terminal."""
import os, pty, re, subprocess, sys, tempfile, threading, time, tty, unittest

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DCCTL = os.path.join(HERE, "dc-module", "dc", "dcctl")


class FakeModule(threading.Thread):
    """Behaves like firmware 0.2.0, with a status line every 50 ms instead of every second."""
    def __init__(self, on=0, watts=2.4, restore=0, deaf=False, silent=False, old=False, ignore=0):
        super().__init__(daemon=True)
        self.on, self.watts, self.restore = on, watts, restore
        self.deaf, self.silent, self.old, self.ignore = deaf, silent, old, ignore
        self.commands, self.stop = [], False
        self.master, slave = pty.openpty()
        tty.setraw(slave); os.set_blocking(self.master, False)
        self.slave, self.port = slave, os.ttyname(slave)
        self.start()

    def run(self):
        got, first = b"", True
        while not self.stop:
            try: got += os.read(self.master, 512)
            except BlockingIOError: pass
            while b"\n" in got:
                line, got = got.split(b"\n", 1)
                if line: self.command(line.decode())
            if not self.silent:
                w = self.watts if self.on else 0
                out = "%d;%.2f;%.2f;%.2f" % (self.on, 19030 if self.on else 248, w / 19 * 1000 if self.on else -1.95, w * 1000)
                if not self.old: out += ";%d" % self.restore
                try: os.write(self.master, (b"\xff" if first else b"") + out.encode() + b"\n")
                except BlockingIOError: pass
                first = False
            time.sleep(0.05)

    def command(self, line):
        self.commands.append(line)
        if self.deaf: return
        if self.ignore: self.ignore -= 1; return
        if line == "PWR_ON": self.on = 1
        elif line == "PWR_OFF": self.on = 0
        elif line == "VERSION": os.write(self.master, b"EXTVER;jetkvm-dc;0.2.0\n")
        elif line in ("RESTORE_MODE_OFF", "RESTORE_MODE_ON", "RESTORE_MODE_LAST_STATE"):
            self.restore = ["RESTORE_MODE_OFF", "RESTORE_MODE_ON", "RESTORE_MODE_LAST_STATE"].index(line)


class Dcctl(unittest.TestCase):
    def run_it(self, fake, *args, **env):
        self.addCleanup(setattr, fake, "stop", True)
        lock = env.pop("DC_LOCK", None) or tempfile.mkstemp()[1]
        self.addCleanup(os.remove, lock)
        r = subprocess.run([sys.executable, DCCTL, *args], text=True, capture_output=True, timeout=30,
                           env={**os.environ, "DC_PORT": fake.port, "DC_LOCK": lock, "DC_CYCLE_SECONDS": "0.3", **env})
        return r.returncode, r.stdout, r.stderr

    def test_status(self):
        rc, out, _ = self.run_it(FakeModule(on=1, watts=40, restore=2), "status")
        self.assertEqual(rc, 0); self.assertIn("ON: 19.03 V", out); self.assertIn("Computer: running", out)
        self.assertIn("returns to its last state", out)

    def test_status_standby_and_off(self):
        self.assertIn("off or asleep", self.run_it(FakeModule(on=1), "status")[1])
        rc, out, _ = self.run_it(FakeModule(), "status")
        self.assertEqual(rc, 0); self.assertIn("OFF", out); self.assertNotIn("Computer", out)

    def test_old_firmware(self):
        self.assertIn("not reported", self.run_it(FakeModule(old=True), "status")[1])

    def test_on_and_off(self):
        for start, command, end in ((0, "on", 1), (1, "on", 1), (1, "off", 0), (0, "off", 0)):
            fake = FakeModule(on=start)
            self.assertEqual(self.run_it(fake, command)[0], 0); self.assertEqual(fake.on, end)

    def test_off_and_cycle_refuse_a_running_computer(self):
        for command in ("off", "cycle"):
            fake = FakeModule(on=1, watts=40)
            rc, _, err = self.run_it(fake, command)
            self.assertEqual(rc, 4); self.assertIn("REFUSED", err); self.assertEqual((fake.on, fake.commands), (1, []))

    def test_limit_is_a_setting(self):
        self.assertEqual(self.run_it(FakeModule(on=1, watts=40), "off", DC_RUNNING_WATTS="50")[0], 0)

    def test_force_off(self):
        fake = FakeModule(on=1, watts=40)
        self.assertEqual(self.run_it(fake, "force-off")[0], 0); self.assertEqual(fake.on, 0)

    def test_cycle(self):
        fake = FakeModule(on=1)
        self.assertEqual(self.run_it(fake, "cycle")[0], 0)
        self.assertEqual((fake.on, fake.commands), (1, ["PWR_OFF", "PWR_ON"]))

    def test_restore_and_version(self):
        fake = FakeModule()
        self.assertEqual(self.run_it(fake, "restore", "last")[0], 0); self.assertEqual(fake.restore, 2)
        self.assertEqual(self.run_it(FakeModule(), "version")[1].strip(), "jetkvm-dc 0.2.0")

    def test_a_lost_command_is_sent_again(self):
        fake = FakeModule(ignore=1)
        self.assertEqual(self.run_it(fake, "on")[0], 0); self.assertEqual(fake.commands, ["PWR_ON"] * 2)

    def test_failures_are_reported(self):
        rc, _, err = self.run_it(FakeModule(deaf=True), "on")
        self.assertEqual(rc, 1); self.assertIn("did not carry out PWR_ON", err)
        rc, _, err = self.run_it(FakeModule(silent=True), "status")
        self.assertEqual(rc, 1); self.assertIn("no status", err)

    def test_wrong_usage(self):
        fake = FakeModule()
        for args in ([], ["of"], ["restore"], ["restore", "x"], ["off", "now"]):
            self.assertEqual(self.run_it(fake, *args)[0], 2)
        self.assertEqual(fake.commands, [])

    def test_commands_wait_for_each_other(self):
        fake, lock = FakeModule(on=1), tempfile.mkstemp()[1]
        env = {**os.environ, "DC_PORT": fake.port, "DC_LOCK": lock, "DC_CYCLE_SECONDS": "1.5"}
        cycle = subprocess.Popen([sys.executable, DCCTL, "cycle"], env=env, stdout=subprocess.DEVNULL)
        while "PWR_OFF" not in fake.commands: time.sleep(0.02)
        rc, out, _ = self.run_it(fake, "status", DC_LOCK=lock)
        self.assertEqual(cycle.wait(10), 0); self.assertEqual(rc, 0); self.assertIn("ON", out)

    def test_web_scripts(self):
        folder = os.path.join(HERE, "dc-module", "scripts")
        for name in os.listdir(folder):
            with open(os.path.join(folder, name)) as script:
                text = script.read()
            self.assertTrue(os.access(os.path.join(folder, name), os.X_OK))
            self.assertEqual(re.search(r"dcctl (\S+) 2>&1\nexit 0\n$", text)[1], name[3:-3])


if __name__ == "__main__":
    unittest.main()
