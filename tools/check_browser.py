# SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
# SPDX-License-Identifier: MIT

"""Open every sanitized attack in a real browser, and see that nothing happens.

    nix develop .#browser -c python3 tools/check_browser.py

`tests/sanitize` holds a document for each published way past an SVG
sanitizer, and beside it what ours makes of it. Every attack there does the
same thing when it works: it asks this server for `/hit/NAME`, from a script or
by loading something. So a sanitized document has worked if opening it at its
own address, where a browser gives it everything it would give a page, asks for
nothing but the document.

The attacks themselves are opened as well. A browser no longer falls for all of
them, and which ones is its business; but if it fell for none, this would be
checking that a silent thing stays silent.
"""

import collections
import concurrent.futures
import http.server
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import threading

CORPUS = pathlib.Path(__file__).resolve().parent.parent / "tests" / "sanitize"
# Fewer than this working means the check has stopped checking.
FEWEST_ATTACKS = 15
AT_ONCE = 4

# How often to open a document that Chromium does not draw.
TRIES = 3

asked = collections.defaultdict(list)


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        # /clean/NAME and /raw/NAME are documents. Anything else was asked for
        # by one.
        parts = self.path.strip("/").split("/")
        if len(parts) == 2 and parts[0] in ("clean", "raw"):
            name = parts[1] + (".clean.svg" if parts[0] == "clean" else ".svg")
            body = (CORPUS / name).read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "image/svg+xml")
        else:
            if self.path != "/favicon.ico":
                asked[self.server.server_port].append(self.path)
            body = b""
            self.send_response(404)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def open_in_browser(browser, which, name):
    """What a document asked for, beyond itself.

    On a busy machine Chromium now and then exits, or hangs, without having
    drawn anything, which says nothing about the document. It is opened again
    when that happens. Whatever it asked for the first time still counts.
    """
    hits = []
    for attempt in range(1, TRIES + 1):
        problem, more = open_once(browser, which, name)
        hits += more
        if problem is None:
            return hits
        print(f"{which}/{name} was not drawn, try {attempt} of {TRIES}: {problem}", file=sys.stderr)
    raise RuntimeError(f"{which}/{name} was not drawn in {TRIES} tries")


def open_once(browser, which, name):
    """What went wrong, if anything did, and what was asked for."""
    problem = None
    # A server each, so that whatever is asked for can only be this one's.
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_port
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        with tempfile.TemporaryDirectory() as profile:
            command = [
                browser,
                "--headless=new",
                "--disable-gpu",
                "--no-first-run",
                "--disable-background-networking",
                "--disable-component-update",
                f"--user-data-dir={profile}",
                # Drawn, because a browser does not fetch what it need not draw.
                f"--screenshot={profile}/shot.png",
                "--window-size=200,200",
                "--virtual-time-budget=1500",
                f"http://127.0.0.1:{port}/{which}/{name}",
            ]
            # It will not run its own sandbox as root, which is what a
            # container is. Everything it opens here is in this repository.
            if os.geteuid() == 0:
                command.insert(1, "--no-sandbox")
            try:
                run = subprocess.run(command, capture_output=True, timeout=60)
                if not os.path.exists(f"{profile}/shot.png"):
                    problem = f"exit {run.returncode}: {run.stderr.decode(errors='replace')[-500:]}"
            except subprocess.TimeoutExpired:
                problem = "it took more than a minute"
    finally:
        server.shutdown()
        server.server_close()
    return problem, asked.pop(port, [])


def main():
    browser = shutil.which("chromium")
    if browser is None:
        sys.exit("no chromium: run this in `nix develop .#browser`")
    names = sorted(
        p.name[: -len(".svg")] for p in CORPUS.glob("*.svg") if not p.name.endswith(".clean.svg")
    )
    with concurrent.futures.ThreadPoolExecutor(AT_ONCE) as pool:
        raw = dict(zip(names, pool.map(lambda n: open_in_browser(browser, "raw", n), names)))
        clean = dict(zip(names, pool.map(lambda n: open_in_browser(browser, "clean", n), names)))

    failed = False
    for name in names:
        print(f"{name:28} {'works' if raw[name] else '-':8} {'sanitized: ' + ('STILL WORKS ' + str(clean[name]) if clean[name] else 'nothing')}")
        failed = failed or bool(clean[name])
    worked = sum(1 for n in names if raw[n])
    print(f"{worked} of {len(names)} attacks work in this browser as they are")
    if worked < FEWEST_ATTACKS:
        print(f"fewer than {FEWEST_ATTACKS}, which says more about this check than about the browser")
        failed = True
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
