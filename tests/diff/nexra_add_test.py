#!/usr/bin/env python3
"""Adding a Nexra panel from the bot asks only the name and the reseller's
login: the Nexra Panel and Marzban addresses come from the config. The
panel API fills the same addresses when they are left out.

Run after run.py (uses the Go database it leaves behind).
"""
import os
import subprocess
import sys
import time

import pymysql

import menu_test
from menu_test import BOT, BIN, HERE, WORK, api, calls, check, http, update

NEXRA, MARZ = "https://weare.nexradns.site/dashboard", "https://drdash.nexradns.site:8000"


def texts(log):
    return " | ".join(p.get("text", "") for p in calls(log, "sendmessage") + calls(log, "editmessagetext"))


def main():
    db = pymysql.connect(unix_socket="/var/run/mysqld/mysqld.sock", user="root", database="difgo", autocommit=True)
    cur = db.cursor()
    cur.execute("DELETE FROM marzban_panel WHERE name_panel IN ('nx1','nx2')")
    menu_test.U = 5000000001  # the bot's admin
    procs = [subprocess.Popen([sys.executable, os.path.join(HERE, "mock.py"), "9202"]),
             subprocess.Popen([BIN, "serve", "-c", os.path.join(WORK, "go.env")],
                              stdout=open(os.path.join(WORK, "nexra_add.log"), "w"), stderr=subprocess.STDOUT)]
    try:
        for _ in range(100):
            try:
                http("GET", BOT + "/healthz")
                break
            except Exception:
                time.sleep(0.1)
        time.sleep(0.5)
        update(msg="/start")
        update(msg="🖥 اضافه کردن پنل")
        update(msg="sekret")
        update(data="typepanel%nexra")
        log = update(msg="nx1")
        check("name → asks the reseller username, not the address", "یوزرنیم ادمین" in texts(log) and NEXRA in texts(log), texts(log))
        update(msg="Arsee")
        log = update(msg="pw123")
        check("password → saved, no Marzban address asked", "مرزبان" not in texts(log), texts(log))
        cur.execute("SELECT url_panel, username_panel, password_panel, marzban_url_direct, type FROM marzban_panel WHERE name_panel='nx1'")
        row = cur.fetchone()
        check("panel stored with the fixed addresses", row == (NEXRA, "Arsee", "pw123", MARZ, "nexra"), row)

        code, b = http("POST", BOT + "/api/v1/panels", {"name": "nx2", "type": "nexra", "username": "Arsee", "password": "p"},
                       {"Authorization": "Bearer owner"})
        cur.execute("SELECT url_panel, marzban_url_direct FROM marzban_panel WHERE name_panel='nx2'")
        row = cur.fetchone()
        check("API: addresses filled when left out", code == 200 and row == (NEXRA, MARZ), (code, b, row))
    finally:
        cur.execute("DELETE FROM marzban_panel WHERE name_panel IN ('nx1','nx2')")
        for p in procs:
            p.terminate()
    print("\n%d failures" % len(menu_test.FAILS))
    sys.exit(1 if menu_test.FAILS else 0)


if __name__ == "__main__":
    main()
