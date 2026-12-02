#!/usr/bin/env python3
"""The two amount modes of SMS auto-confirm:

* unique (default): the customer is quoted the price plus a few toman;
* exact: the customer is quoted the price itself, asking again replaces the
  customer's older order for it, and a bank SMS for that amount confirms it.

Run after run.py (uses the Go database it leaves behind).
"""
import hashlib
import hmac
import json
import os
import subprocess
import sys
import time
import urllib.request
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

import pymysql

import menu_test
from menu_test import BOT, BIN, HERE, U, WORK, api, check, http
from copy_test import copy_button, flow, toman_in


def send_sms(key, body):
    raw = json.dumps({"action": "sms", "sender": "B.QMEHRIRAN", "body": body,
                      "sent_at": time.strftime("%Y-%m-%d %H:%M:%S")}).encode()
    sig = hmac.new(key.encode(), raw, hashlib.sha256).hexdigest()
    req = urllib.request.Request(BOT + "/autopay.php", data=raw, method="POST",
                                 headers={"Content-Type": "application/json", "X-Autopay-Signature": sig})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read())


def ago(minutes):
    """A time the bot would have stored (Tehran), minutes ago."""
    return (datetime.now(ZoneInfo("Asia/Tehran")) - timedelta(minutes=minutes)).strftime("%Y-%m-%d %H:%M:%S")


def main():
    db = pymysql.connect(unix_socket="/var/run/mysqld/mysqld.sock", user="root", database="difgo", autocommit=True, charset="utf8mb4")
    cur = db.cursor()
    cur.execute("UPDATE setting SET copy_cart = '1'")
    cur.execute("UPDATE PaySetting SET ValuePay = 'oncard' WHERE NamePay = 'Cartstatus'")
    cur.execute("UPDATE autopay_order SET status = 'expired' WHERE status = 'open'")
    procs = [subprocess.Popen([sys.executable, os.path.join(HERE, "mock.py"), "9202"]),
             subprocess.Popen([BIN, "serve", "-c", os.path.join(WORK, "go.env")],
                              stdout=open(os.path.join(WORK, "autopay_mode.log"), "w"), stderr=subprocess.STDOUT)]
    try:
        for _ in range(100):
            try:
                http("GET", BOT + "/healthz")
                break
            except Exception:
                time.sleep(0.1)
        time.sleep(0.5)
        code, b = api("PUT", "/autopay", {"mode": "sms"})
        d = b.get("data", b) if isinstance(b, dict) else {}
        check("unique is the default", code == 200 and d.get("amount_mode") == "unique", b)
        text, _ = flow(150000)
        amt = toman_in(text)
        check("unique: quoted price + a few toman", amt and 150000 < amt <= 150300, (amt, text[:200]))

        code, b = api("PUT", "/autopay", {"amount_mode": "exact"})
        d = b.get("data", b) if isinstance(b, dict) else {}
        check("switch to exact", code == 200 and d.get("amount_mode") == "exact" and d.get("mode") == "sms", b)
        flow(150000)
        text, btn = flow(150000)  # asked twice: the first order is replaced
        amt = toman_in(text)
        check("exact: quoted the price itself", amt == 150000, (amt, text[:200]))
        check("exact: no 'this number is yours' line", "مخصوص سفارش شماست" not in text, text)
        check("exact: rial copy button still right", btn and btn["copy_text"]["text"] == "1500000", btn)
        cur.execute("SELECT COUNT(*) FROM autopay_order WHERE id_user = %s AND status = 'open' AND amount = 150000", (U,))
        check("exact: one open order per customer and amount", cur.fetchone()[0] == 1)

        cur.execute("SELECT Balance FROM user WHERE id = %s", (U,))
        before = int(float(cur.fetchone()[0]))
        cur.execute("SELECT device_key FROM autopay LIMIT 1")
        key = cur.fetchone()[0]
        res = send_sms(key, "بانک مهر ايران\nواريز 1,500,000 ريال\nمانده 9,000,000 ريال")
        check("exact: the bank SMS confirms it", res.get("result") == "paid", res)
        time.sleep(0.3)
        cur.execute("SELECT Balance FROM user WHERE id = %s", (U,))
        after = int(float(cur.fetchone()[0]))
        check("exact: wallet charged 150,000", after - before == 150000, (before, after))

        # ---- the one-hour limit
        check("customer is told the hour limit", "یک ساعت" in text, text[-300:])
        text, _ = flow(150000)  # a fresh order...
        cur.execute("UPDATE autopay_order SET created_at = %s WHERE id_user = %s AND status = 'open'", (ago(70), U))
        http("POST", menu_test.MOCK + "/__clear/" + menu_test.TOKEN)
        flow(170000)  # anyone asking for an amount expires the stale orders
        log = http("GET", menu_test.MOCK + "/__log/" + menu_test.TOKEN)[1]
        cur.execute("SELECT status FROM autopay_order WHERE id_user = %s AND amount = 150000 ORDER BY id DESC LIMIT 1", (U,))
        check("after an hour the order expires", cur.fetchone()[0] == "expired")
        told = [c for c in menu_test.calls(log, "sendmessage") if "مهلت پرداخت تمام شد" in c.get("text", "")]
        check("and the customer is told", told and all(str(t["chat_id"]) == str(U) for t in told), told)
        cur.execute("SELECT Balance FROM user WHERE id = %s", (U,))
        before = int(float(cur.fetchone()[0]))
        res = send_sms(key, "واريز 1,500,000 ريال\nمانده 1,000,000")
        check("a deposit 70 min after the quote still counts (late SMS)", res.get("result") == "paid", res)
        cur.execute("SELECT Balance FROM user WHERE id = %s", (U,))
        check("late deposit charged", int(float(cur.fetchone()[0])) - before == 150000)
        cur.execute("UPDATE autopay_order SET status = 'expired', created_at = %s WHERE id_user = %s AND status = 'open'", (ago(80), U))
        res = send_sms(key, "واريز 1,700,000 ريال\nمانده 2,000,000")
        check("a deposit 80 min after the quote is not matched", res.get("result") == "unmatched", res)

        code, b = api("PUT", "/autopay", {"amount_mode": "nonsense"})
        check("bad mode refused", code == 400, b)
        api("PUT", "/autopay", {"mode": "off", "amount_mode": "unique"})
    finally:
        cur.execute("UPDATE setting SET copy_cart = '0'")
        for p in procs:
            p.terminate()
    print("\n%d failures" % len(menu_test.FAILS))
    sys.exit(1 if menu_test.FAILS else 0)


if __name__ == "__main__":
    main()
