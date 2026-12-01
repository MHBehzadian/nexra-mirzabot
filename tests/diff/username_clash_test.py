#!/usr/bin/env python3
"""A customer without a Telegram username buys a service:

* the account name is built from the numeric id, not "not_username_…"
  (shared by every such customer of every bot on one panel);
* the name turns out to be taken by another admin's user, which this
  admin's lookup cannot see: the bot retries under a fresh name, moves the
  invoice to it and delivers, with no error to the admins;
* tapping the old (discount) pay button again builds nothing.

Run after run.py (uses the Go database it leaves behind).
"""
import os
import subprocess
import sys
import time

import pymysql

import menu_test
from menu_test import BOT, BIN, HERE, MOCK, TOKEN, WORK, calls, check, http

U = 7000000077
ADMIN = "5000000001"
UID = [5000]


def update(msg=None, data=None):
    UID[0] += 1
    frm = {"id": U, "is_bot": False, "first_name": "nouser"}  # no username
    if data is not None:
        u = {"update_id": UID[0], "callback_query": {"id": "cq%d" % UID[0], "from": frm, "data": data,
             "message": {"message_id": 777, "date": 1, "chat": {"id": U, "type": "private"}, "text": "menu"}}}
    else:
        u = {"update_id": UID[0], "message": {"message_id": 5, "date": 1, "chat": {"id": U, "type": "private"}, "from": frm, "text": msg}}
    http("POST", MOCK + "/__clear/" + TOKEN)
    http("POST", BOT + "/index.php", u)
    time.sleep(0.4)
    return http("GET", MOCK + "/__log/" + TOKEN)[1]


def texts(log, to=None):
    return [p.get("text", "") for p in calls(log, "sendmessage") + calls(log, "editmessagetext")
            if to is None or str(p.get("chat_id")) == str(to)]


def main():
    db = pymysql.connect(unix_socket="/var/run/mysqld/mysqld.sock", user="root", database="difgo", autocommit=True, charset="utf8mb4")
    cur = db.cursor()
    cur.execute("SELECT text FROM textbot WHERE id_text = 'text_sell'")
    text_sell = cur.fetchone()[0]
    cur.execute("SELECT MethodUsername FROM marzban_panel WHERE name_panel = 'Germany'")
    old_method = cur.fetchone()[0]
    # "Telegram username + random", the method that gave every username-less
    # customer the same "not_username_" prefix
    cur.execute("UPDATE marzban_panel SET MethodUsername = %s WHERE name_panel = 'Germany'", ("نام کاربری + حروف و عدد رندوم",))
    cur.execute("DELETE FROM invoice WHERE id_user = %s", (U,))
    procs = [subprocess.Popen([sys.executable, os.path.join(HERE, "mock.py"), "9202"]),
             subprocess.Popen([BIN, "serve", "-c", os.path.join(WORK, "go.env")],
                              stdout=open(os.path.join(WORK, "clash.log"), "w"), stderr=subprocess.STDOUT)]
    try:
        for _ in range(100):
            try:
                http("GET", BOT + "/healthz")
                break
            except Exception:
                time.sleep(0.1)
        time.sleep(0.5)
        update(msg="/start")
        cur.execute("UPDATE user SET Balance = 500000 WHERE id = %s", (U,))
        http("POST", MOCK + "/__taken/%d_" % U)  # another admin already has a user with this name
        update(msg=text_sell)
        update(data="location_1")
        log = update(data="prodcutservice_aa01")
        invoice_name = None
        cur.execute("SELECT Processing_value_tow FROM user WHERE id = %s", (U,))
        invoice_name = cur.fetchone()[0]
        check("name built from the numeric id", invoice_name.startswith("%d_" % U) and "not_username" not in invoice_name, invoice_name)

        log = update(data="confirmandgetservice")
        users = http("GET", MOCK + "/__users")[1]
        mine = [n for n in users if n.startswith("%d_" % U)]
        check("delivered under a fresh name after the clash", len(mine) == 1 and mine[0] != invoice_name, (mine, invoice_name))
        cur.execute("SELECT username, Status FROM invoice WHERE id_user = %s", (U,))
        rows = cur.fetchall()
        check("invoice moved to the name actually made", len(rows) == 1 and mine and rows[0][0] == mine[0], rows)
        admin_errors = [t for t in texts(log, ADMIN) if "خطا" in t]
        check("no error to the admins", not admin_errors, admin_errors)
        to_user = " ".join(str(c["params"].get("text", "")) + str(c["params"].get("caption", ""))
                           for c in log if str(c["params"].get("chat_id")) == str(U))
        check("customer got the service", mine and mine[0] in to_user, to_user[:300])

        # the discount pay button on the old invoice, tapped again
        log = update(data="confirmandgetserviceDiscount")
        users2 = http("GET", MOCK + "/__users")[1]
        cur.execute("SELECT COUNT(*) FROM invoice WHERE id_user = %s", (U,))
        check("old pay button builds nothing", len(users2) == len(users) and cur.fetchone()[0] == 1, len(users2) - len(users))
    finally:
        cur.execute("UPDATE marzban_panel SET MethodUsername = %s WHERE name_panel = 'Germany'", (old_method,))
        for p in procs:
            p.terminate()
    print("\n%d failures" % len(menu_test.FAILS))
    sys.exit(1 if menu_test.FAILS else 0)


if __name__ == "__main__":
    main()
