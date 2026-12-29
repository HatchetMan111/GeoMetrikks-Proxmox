#!/usr/bin/env python3
"""UI-, PWA- und Offline-Check für GeoMetrikks (Playwright/Chromium).

Prüft eine laufende Instanz:
  - Mobile 320/360/375/390/414/430 px + Tablet 768 + Desktop 1024/1280/1440/1920:
    kein horizontales Scrollen, keine Überläufer, Inputs/Touch-Ziele (Upstream-UI)
  - Login-Seite (ausgeloggt) auf Mobil + Desktop
  - PWA: Manifest-Link (per JS injiziert), Manifest-Felder, Icons 192/512/maskable,
    apple-touch-icon 180, viewport-fit=cover, theme-color, /sw.js
  - Optional Offline/SW über Secure Context (OFFLINE_BASE, z. B. SSH-Tunnel auf localhost)

Usage:
  BASE_URL=http://10.120.1.148:8000 GM_USER=admin GM_PASS=... python3 harness/ui_check.py
  BASE_URL=... SHOTS_DIR=/tmp/gm-shots python3 harness/ui_check.py
"""
from __future__ import annotations

import json
import os
import sys
import urllib.error
import urllib.request

from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:8000").rstrip("/")
USER = os.environ.get("GM_USER", "admin")
PASS = os.environ.get("GM_PASS", "")
SHOTS = os.environ.get("SHOTS_DIR", "")
OFFLINE_BASE = os.environ.get("OFFLINE_BASE", "").rstrip("/")
MOBILE_WIDTHS = [320, 360, 375, 390, 414, 430]
DESKTOP_WIDTHS = [768, 1024, 1280, 1440, 1920]
HEIGHT = 900
CHROME_ARGS = ["--use-gl=swiftshader", "--enable-webgl", "--ignore-gpu-blocklist"]

PASSED = 0
ISSUES: list[str] = []
UPSTREAM: list[str] = []
VERBOSE = bool(os.environ.get("UI_VERBOSE"))


def ok(msg: str) -> None:
    global PASSED
    PASSED += 1
    if VERBOSE:
        print(f"  ✔ {msg}")


def issue(msg: str) -> None:
    ISSUES.append(msg)
    print(f"  ✘ {msg}")


def upstream(msg: str) -> None:
    if msg not in UPSTREAM:
        UPSTREAM.append(msg)
    if VERBOSE:
        print(f"  ℹ Upstream: {msg}")


def login_cookie() -> str:
    data = json.dumps({"username": USER, "password": PASS}).encode()
    req = urllib.request.Request(
        BASE + "/api/v1/auth/login", data=data,
        headers={"Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=15) as resp:
        body = resp.read().decode()
        cookies = resp.headers.get("Set-Cookie", "")
    if resp.status != 200:
        raise SystemExit(f"Login fehlgeschlagen: HTTP {resp.status} {body[:120]}")
    for part in cookies.split(";"):
        if part.strip().startswith("session="):
            return part.strip().split("=", 1)[1]
    raise SystemExit("Kein session-Cookie bei Login erhalten")


def http_status(url: str) -> tuple[int, str]:
    try:
        req = urllib.request.Request(url)
        with urllib.request.urlopen(req, timeout=15) as resp:
            return resp.status, resp.headers.get("Content-Type", "")
    except urllib.error.HTTPError as e:
        return e.code, ""
    except Exception:
        return 0, ""


AUDIT_JS = r"""
() => {
  const de = document.documentElement, body = document.body;
  const winW = window.innerWidth;
  const overflow = Math.max(de.scrollWidth, body.scrollWidth) - winW;
  const sx0 = window.scrollX;
  window.scrollTo(200, 0);
  const scrolledX = window.scrollX;
  window.scrollTo(sx0, window.scrollY);
  const visible = el => {
    const r = el.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0) return false;
    const s = getComputedStyle(el);
    return s.display !== 'none' && s.visibility !== 'hidden' && s.opacity !== '0';
  };
  const clippedByAncestor = el => {
    for (let p = el.parentElement; p && p !== body && p !== de; p = p.parentElement) {
      const s = getComputedStyle(p);
      if (['auto', 'scroll', 'hidden', 'clip'].includes(s.overflowX)) return true;
      if (s.clipPath && s.clipPath !== 'none') return true;
    }
    return false;
  };
  const overflowers = [];
  for (const el of document.querySelectorAll('body *')) {
    if (!visible(el)) continue;
    const r = el.getBoundingClientRect();
    if ((r.right > winW + 1 || r.left < -1) && !clippedByAncestor(el)) {
      overflowers.push(el.tagName.toLowerCase() + '.' + String(el.className || '').slice(0, 40) + ' right=' + Math.round(r.right));
    }
  }
  const inputs = [...document.querySelectorAll('input, select, textarea')].filter(visible).map(el => ({
    name: el.name || el.id || el.type || '',
    fs: parseFloat(getComputedStyle(el).fontSize) || 0,
    h: Math.round(el.getBoundingClientRect().height),
  }));
  const targets = [...document.querySelectorAll('button, a[href], input, select, textarea')]
    .filter(visible)
    .map(el => ({ tag: el.tagName.toLowerCase(), name: el.name || el.id || (el.innerText || '').trim().slice(0, 20), h: Math.round(el.getBoundingClientRect().height) }));
  const smallTargets = targets.filter(t => t.h < 40);
  return {
    overflow, scrolledX,
    overflowX: getComputedStyle(de).overflowX,
    overflowers: overflowers.slice(0, 10),
    inputs, smallTargets: smallTargets.slice(0, 12), smallCount: smallTargets.length,
    bodyText: body.innerText.slice(0, 300),
  };
}
"""


def make_ctx(browser, width: int, mobile: bool, cookie: str | None):
    kwargs = dict(viewport={"width": width, "height": HEIGHT}, locale="en-US")
    if mobile:
        kwargs.update(is_mobile=True, has_touch=True, device_scale_factor=3)
    ctx = browser.new_context(**kwargs)
    if cookie:
        ctx.add_cookies([{"name": "session", "value": cookie, "url": BASE}])
    return ctx


def shot(page, name: str) -> None:
    if not SHOTS:
        return
    os.makedirs(SHOTS, exist_ok=True)
    page.screenshot(path=os.path.join(SHOTS, name), full_page=False)


def check_layout(page, label: str, mobile: bool) -> None:
    a = page.evaluate(AUDIT_JS)
    if a["overflow"] > 1:
        issue(f"{label}: horizontaler Overflow {a['overflow']}px – {a['overflowers'][:3]}")
    else:
        ok(f"{label}: kein horizontaler Overflow")
    if a["scrolledX"] != 0:
        issue(f"{label}: Seite lässt sich horizontal schieben (scrollX={a['scrolledX']})")
    else:
        ok(f"{label}: scrollX bleibt 0")
    if a["overflowers"]:
        issue(f"{label}: Überläufer – {a['overflowers'][:3]}")
    else:
        ok(f"{label}: keine Überläufer")
    if mobile:
        bad_fs = [i for i in a["inputs"] if i["fs"] < 16]
        for i in bad_fs:
            upstream(f"{label}: Input '{i['name']}' hat {i['fs']:.0f}px (<16px, iOS-Auto-Zoom)")
        if a["inputs"] and not bad_fs:
            ok(f"{label}: alle Inputs ≥16px")
        for t in a["smallTargets"][:6]:
            upstream(f"{label}: Touch-Ziel '{t['name'] or t['tag']}' {t['h']}px hoch (<40px)")
        if a["smallCount"] == 0:
            ok(f"{label}: alle Touch-Ziele ≥40px")
    print(f"    {label}: Text={a['bodyText'][:90]!r}")


def check_pwa(page) -> None:
    href = page.evaluate("() => { const l = document.querySelector('link[rel=\"manifest\"]'); return l ? l.getAttribute('href') : null; }")
    if not href:
        issue("PWA: kein <link rel=manifest> (wird erst per JS injiziert?)")
        return
    ok(f"PWA: Manifest-Link vorhanden ({href})")
    man_url = href if href.startswith("http") else BASE + ("" if href.startswith("/") else "/") + href
    st, ct = http_status(man_url)
    if st != 200:
        issue(f"PWA: Manifest {man_url} → HTTP {st}")
        return
    ok(f"PWA: Manifest HTTP 200 ({ct})")
    with urllib.request.urlopen(man_url, timeout=15) as r:
        man = json.loads(r.read().decode())
    for key in ("name", "short_name", "start_url", "display", "theme_color", "background_color"):
        if not man.get(key):
            issue(f"PWA: Manifest-Feld '{key}' fehlt")
        else:
            ok(f"PWA: Manifest {key}={man.get(key)!r}")
    if man.get("display") != "standalone":
        issue(f"PWA: display={man.get('display')!r} (erwartet 'standalone')")
    icons = man.get("icons") or []
    sizes = " ".join(str(i.get("sizes", "")) + ":" + str(i.get("purpose", "any")) for i in icons)
    for need in ("192x192", "512x512"):
        if need not in sizes:
            issue(f"PWA: Icon {need} fehlt im Manifest ({sizes})")
        else:
            ok(f"PWA: Icon {need} im Manifest")
    if "maskable" not in sizes:
        issue(f"PWA: kein maskable Icon im Manifest ({sizes})")
    else:
        ok("PWA: maskable Icon im Manifest")
    for ic in icons[:6]:
        src = ic.get("src", "")
        url = src if src.startswith("http") else BASE + src
        st, ct = http_status(url)
        if st != 200:
            issue(f"PWA: Icon {src} → HTTP {st}")
        else:
            ok(f"PWA: Icon {src} → 200")
    # apple-touch-icon + viewport + theme-color
    meta = page.evaluate("""() => ({
      ati: (document.querySelector('link[rel="apple-touch-icon"]') || {}).href || null,
      viewport: (document.querySelector('meta[name="viewport"]') || {}).content || '',
      theme: (document.querySelector('meta[name="theme-color"]') || {}).content || '',
      appleCapable: (document.querySelector('meta[name="apple-mobile-web-app-capable"]') || {}).content || '',
      title: document.title,
    })""")
    if not meta["ati"]:
        issue("PWA: apple-touch-icon fehlt")
    else:
        st, _ = http_status(meta["ati"])
        if st != 200:
            issue(f"PWA: apple-touch-icon → HTTP {st}")
        else:
            ok(f"PWA: apple-touch-icon 200 ({meta['ati']})")
        dim = page.evaluate("""() => { const l = document.querySelector('link[rel="apple-touch-icon"]');
          return new Promise(res => { const im = new Image(); im.onload = () => res(im.naturalWidth + 'x' + im.naturalHeight); im.onerror = () => res('error'); im.src = l.href; }); }""")
        if dim != "180x180":
            issue(f"PWA: apple-touch-icon Größe {dim} (erwartet 180x180)")
        else:
            ok("PWA: apple-touch-icon 180x180")
    if "viewport-fit=cover" not in meta["viewport"]:
        issue(f"PWA: viewport ohne viewport-fit=cover ({meta['viewport']})")
    else:
        ok("PWA: viewport-fit=cover")
    if not meta["theme"]:
        issue("PWA: theme-color Meta fehlt")
    else:
        ok(f"PWA: theme-color {meta['theme']}")
    st, ct = http_status(BASE + "/sw.js")
    if st != 200:
        issue(f"PWA: /sw.js → HTTP {st}")
    else:
        ok(f"PWA: /sw.js → 200 ({ct})")


def check_offline(browser, cookie: str) -> None:
    if not OFFLINE_BASE:
        return
    print("\n── Offline/SW-Test über Secure Context:", OFFLINE_BASE)
    ctx = make_ctx(browser, 1280, False, None)
    ctx.add_cookies([{"name": "session", "value": cookie, "url": OFFLINE_BASE}])
    page = ctx.new_page()
    errs: list[str] = []
    page.on("pageerror", lambda e: errs.append(str(e)[:120]))
    try:
        page.goto(OFFLINE_BASE + "/", wait_until="domcontentloaded", timeout=30000)
        page.wait_for_timeout(4000)
        sw = page.evaluate("""async () => {
          if (!('serviceWorker' in navigator)) return 'unsupported';
          const reg = await navigator.serviceWorker.ready;
          return reg && reg.active ? 'active:' + reg.scope : 'not-ready';
        }""")
        if str(sw).startswith("active:"):
            ok(f"SW im Secure Context: {sw}")
        else:
            issue(f"SW nicht aktiv: {sw}")
        page.wait_for_timeout(1500)
        # Erster Besuch wird nicht vom SW kontrolliert; ein Online-Reload füllt
        # den app-shell-Cache (NetworkFirst), danach greift der Offline-Fallback.
        page.reload(wait_until="domcontentloaded", timeout=30000)
        page.wait_for_timeout(3000)
        controlled = page.evaluate("() => !!navigator.serviceWorker.controller")
        if controlled:
            ok("SW kontrolliert die Seite nach Reload")
        else:
            issue("SW kontrolliert die Seite auch nach Reload nicht")
        ctx.set_offline(True)
        page.reload(wait_until="domcontentloaded", timeout=30000)
        page.wait_for_timeout(3500)
        txt = page.inner_text("body")[:200].replace("\n", " | ")
        print(f"    Offline-Ansicht: {txt!r}")
        if len(txt.strip()) < 10:
            issue("Offline: leere Seite (kein App-Shell-Fallback)")
        elif any(w in txt.lower() for w in ("offline", "connection", "network", "metrikks")):
            ok(f"Offline: App-Shell/Offline-Meldung sichtbar ({txt[:80]!r})")
        else:
            upstream(f"Offline: Seite rendert ohne klare Offline-Meldung ({txt[:80]!r})")
        if errs:
            upstream(f"Offline: JS-Fehler {errs[:2]}")
        ctx.set_offline(False)
        page.wait_for_timeout(1200)
    except Exception as e:  # noqa: BLE001
        issue(f"Offline-Test Exception: {str(e)[:140]}")
    finally:
        ctx.close()


def main() -> int:
    cookie = login_cookie()
    print(f"Login OK ({USER}) – prüfe {BASE}")
    console_errors: list[str] = []
    with sync_playwright() as pw:
        browser = pw.chromium.launch(args=CHROME_ARGS)

        # Desktop + Tablet (eingeloggt)
        print("\n── Desktop/Tablet")
        for w in DESKTOP_WIDTHS:
            ctx = make_ctx(browser, w, False, cookie)
            page = ctx.new_page()
            page.on("console", lambda m: console_errors.append(m.text[:140]) if m.type == "error" else None)
            page.on("pageerror", lambda e: console_errors.append("pageerror: " + str(e)[:140]))
            page.on("response", lambda r: console_errors.append(f"HTTP {r.status} {r.url[:100]}") if r.status >= 400 else None)
            page.goto(BASE + "/", wait_until="domcontentloaded", timeout=30000)
            page.wait_for_timeout(3000)
            check_layout(page, f"Desktop {w}px", False)
            if w == 1440:
                shot(page, "dash-1440.png")
                check_pwa(page)
                page.goto(BASE + "/map", wait_until="domcontentloaded", timeout=30000)
                page.wait_for_timeout(3500)
                check_layout(page, "Desktop 1440px /map", False)
                shot(page, "map-1440.png")
            if w == 768:
                shot(page, "dash-768.png")
            ctx.close()

        # Mobile (eingeloggt)
        print("\n── Mobile (eingeloggt)")
        for w in MOBILE_WIDTHS:
            ctx = make_ctx(browser, w, True, cookie)
            page = ctx.new_page()
            page.goto(BASE + "/", wait_until="domcontentloaded", timeout=30000)
            page.wait_for_timeout(2500)
            check_layout(page, f"Mobile {w}px", True)
            if w == 390:
                shot(page, "dash-390.png")
            ctx.close()

        # Login-Seite (ausgeloggt)
        print("\n── Login-Seite (ausgeloggt)")
        for w, mob in ((1440, False), (390, True), (320, True)):
            ctx = make_ctx(browser, w, mob, None)
            page = ctx.new_page()
            page.goto(BASE + "/login", wait_until="domcontentloaded", timeout=30000)
            page.wait_for_timeout(1800)
            check_layout(page, f"Login {w}px", mob)
            if w == 1440:
                shot(page, "login-1440.png")
            if w == 390:
                shot(page, "login-390.png")
            ctx.close()

        # Offline/SW (Secure Context)
        check_offline(browser, cookie)
        browser.close()

    if console_errors:
        uniq = sorted(set(console_errors))[:6]
        issue(f"Browser-Konsole/Netzwerk: {len(console_errors)} Fehler – {uniq}")
    else:
        ok("Browser-Konsole/Netzwerk: keine Fehler/404")

    print("\n════════════════════════════════════════════════════════════")
    print(f"UI-CHECK: {PASSED} grün, {len(ISSUES)} Probleme, {len(UPSTREAM)} Upstream-Hinweise")
    if UPSTREAM:
        print("Upstream-Hinweise (nicht durch Installer änderbar):")
        for u in UPSTREAM:
            print(f"  ℹ {u}")
    if ISSUES:
        print("Probleme:")
        for i in ISSUES:
            print(f"  ✘ {i}")
        return 1
    print("ERGEBNIS: UI-CHECK GRÜN")
    return 0


if __name__ == "__main__":
    sys.exit(main())
