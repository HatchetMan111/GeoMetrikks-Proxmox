#!/usr/bin/env python3
"""Erzeugt die README-Vorschaubilder (Desktop 1440×900, Mobil 390×844) von
einer laufenden GeoMetrikks-Instanz (eingeloggt, Overview mit echten Daten
aus dem Live-Test).

Usage:
  BASE_URL=http://10.120.1.148:8000 GM_USER=admin GM_PASS=… OUT_DIR=docs \
    python3 harness/capture_preview.py
"""
from __future__ import annotations

import json
import os
import sys
import urllib.request

from PIL import Image
from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:8000").rstrip("/")
USER = os.environ.get("GM_USER", "admin")
PASS = os.environ.get("GM_PASS", "")
OUT_DIR = os.environ.get("OUT_DIR", "docs")
ARGS = ["--use-gl=swiftshader", "--enable-webgl", "--ignore-gpu-blocklist"]


def login_cookie() -> str:
    data = json.dumps({"username": USER, "password": PASS}).encode()
    req = urllib.request.Request(
        BASE + "/api/v1/auth/login", data=data,
        headers={"Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=15) as resp:
        cookies = resp.headers.get("Set-Cookie", "")
    for part in cookies.split(";"):
        if part.strip().startswith("session="):
            return part.strip().split("=", 1)[1]
    raise SystemExit("Kein session-Cookie erhalten")


def optimize(path: str) -> None:
    im = Image.open(path).convert("RGB")
    im.save(path, "PNG", optimize=True)
    if os.path.getsize(path) > 500 * 1024:
        im.quantize(colors=256, method=Image.Quantize.MEDIANCUT).save(path, "PNG", optimize=True)
    print(f"{path}: {os.path.getsize(path) // 1024} KB")


def capture(browser, cookie: str, width: int, height: int, mobile: bool, out: str) -> None:
    kwargs = dict(viewport={"width": width, "height": height}, locale="en-US")
    if mobile:
        kwargs.update(is_mobile=True, has_touch=True)
    ctx = browser.new_context(**kwargs)
    ctx.add_cookies([{"name": "session", "value": cookie, "url": BASE}])
    page = ctx.new_page()
    page.goto(BASE + "/", wait_until="domcontentloaded", timeout=30000)
    page.wait_for_selector("text=Overview", timeout=20000)
    page.wait_for_timeout(4500)
    # Repaint erzwingen (SwiftShader liefert sonst bei dsf=2 ein veraltetes
    # Frame mit offenem Mobile-Drawer, obwohl der DOM bereits geschlossen ist).
    page.evaluate("() => { window.scrollTo(0, 1); window.scrollTo(0, 0); }")
    page.wait_for_timeout(600)
    page.screenshot(path=out, full_page=False)
    ctx.close()


def main() -> int:
    os.makedirs(OUT_DIR, exist_ok=True)
    cookie = login_cookie()
    desktop = os.path.join(OUT_DIR, "preview.png")
    mobile = os.path.join(OUT_DIR, "preview-mobile.png")
    with sync_playwright() as pw:
        browser = pw.chromium.launch(args=ARGS)
        capture(browser, cookie, 1440, 900, False, desktop)
        capture(browser, cookie, 390, 844, True, mobile)
        browser.close()
    optimize(desktop)
    optimize(mobile)
    print("Vorschaubilder erstellt:", desktop, mobile)
    return 0


if __name__ == "__main__":
    sys.exit(main())
