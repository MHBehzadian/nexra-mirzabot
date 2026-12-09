#!/usr/bin/env python3
"""With the inline main menu, a keyboard left under the text field (accept
the rules, back…) is removed when the main menu comes next.

Run after run.py (uses the Go database it leaves behind).
"""
import json
import os
import subprocess
import sys
import time

import pymysql

import menu_test
from menu_test import BOT, BIN, HERE, U, WORK, api, calls, check, http, update

RULES_OK = "✅ قوانین را می پذیرم"


def removed(log):
    """index of the keyboard-removing message, and of the main menu"""
    rm = menu = None
    for i, c in enumerate(log):
        if c["method"] != "sendmessage":
            continue
        kb = c["params"].get("reply_markup")
        kb = json.loads(kb) if isinstance(kb, str) else kb or {}
        if kb.get("remove_keyboard"):
            rm = i
        for row in kb.get("inline_keyboard", []):
            if any(str(b.get("callback_data", "")).startswith("menu_") or "callback_data" in b for b in row):
                menu = i if menu is None else menu
    return rm, menu


def main():
    db = pymysql.connect(unix_socket="/var/run/mysqld/mysqld.sock", user="root", database="difgo", autocommit=True, charset="utf8mb4")
    cur = db.cursor()
    cur.execute("UPDATE setting SET roll_Status = '1'")
    cur.execute("UPDATE user SET roll_Status = '0' WHERE id = %s", (U,))
    procs = [subprocess.Popen([sys.executable, os.path.join(HERE, "mock.py"), "9202"]),
             subprocess.Popen([BIN, "serve", "-c", os.path.join(WORK, "go.env")],
                              stdout=open(os.path.join(WORK, "replykb.log"), "w"), stderr=subprocess.STDOUT)]
    try:
        for _ in range(100):
            try:
                http("GET", BOT + "/healthz")
                break
            except Exception:
                time.sleep(0.1)
        time.sleep(0.5)
        code, b = api("PUT", "/buttons", {"mode": "inline"})
        check("inline main menu on", code == 200, b)
        log = update(msg="سلام")
        kb = [c["params"].get("reply_markup") for c in log if c["method"] == "sendmessage"]
        check("rules shown with the accept keyboard", any("keyboard" in json.dumps(k, ensure_ascii=False) and "قوانین" in json.dumps(k, ensure_ascii=False) for k in kb), kb)
        log = update(msg=RULES_OK)
        rm, menu = removed(log)
        check("accepting the rules removes that keyboard", rm is not None, [c["method"] for c in log])
        check("…before the inline main menu", rm is not None and menu is not None and rm < menu, (rm, menu))
        check("the helper message is deleted", any(c["method"] == "deletemessage" for c in log), [c["method"] for c in log])

        # a back keyboard from another step goes too when the menu comes
        # back on its own (support message: back keyboard, then the menu)
        log = update(data="support")
        log = update(msg="سلام پشتیبانی")
        rm, menu = removed(log)
        check("menu after a support message removes the back keyboard", rm is not None and menu is not None and rm < menu,
              [(c["method"], str(c["params"].get("reply_markup"))[:60]) for c in log])
        # nothing extra when no keyboard is left
        log = update(data="support")
        update(msg="سلام دوباره")
        log = update(data="support")
        rm, _ = removed(log)
        check("no removal when nothing is left", rm is None, [c["method"] for c in log])
    finally:
        api("PUT", "/buttons", {"mode": "reply"})
        cur.execute("UPDATE setting SET roll_Status = '0'")
        cur.execute("UPDATE user SET roll_Status = '1' WHERE id = %s", (U,))
        for p in procs:
            p.terminate()
    print("\n%d failures" % len(menu_test.FAILS))
    sys.exit(1 if menu_test.FAILS else 0)


if __name__ == "__main__":
    main()
