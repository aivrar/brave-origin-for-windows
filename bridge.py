#!/usr/bin/env python3
"""Template bridge shim for the Brave app.

The template's GUI mode (src/main.c:appStartBridge) requires every app to
provide a bridge.py. The template launches it, polls /api/status for up to
120 s, then navigates the webview to this server.

We don't need a full bridge — the real UI is served by websockify on port
9611 and the control API by control.py on 9612, both launched by start.sh.
bridge.py's job is:

    1. If the service stack isn't already up, spawn /opt/app/start.sh.
    2. Serve /api/status (200 once websockify is reachable on 9611).
    3. Serve /  — HTML that JS-redirects the browser to the real UI.
    4. On SIGTERM (template shutdown), run /opt/app/stop.sh and exit.

The redirect page first keeps the hostname that the Windows WebView used to
reach this bridge. That is the WSL VM address in the older NAT launcher and
localhost in the current launcher, including WSL2 mirrored networking. The
resolved distro IP remains a delayed fallback for older NAT installations
where WSL localhost forwarding is unavailable.
"""
import http.server
import os
import signal
import socket
import subprocess
import sys
import time

BRIDGE_PORT   = int(os.environ.get("BRIDGE_PORT", 9091))
APP_PORT      = 9611   # websockify
CONTROL_PORT  = 9612   # control.py sidecar
START_SCRIPT  = "/opt/app/start.sh"
STOP_SCRIPT   = "/opt/app/stop.sh"


def is_port_up(port, host="127.0.0.1", timeout=0.4):
    try:
        s = socket.socket()
        s.settimeout(timeout)
        s.connect((host, port))
        s.close()
        return True
    except Exception:
        return False


def get_distro_ip():
    """Best-effort resolution of this distro's eth0 IP — the one the Windows
    host can reach directly. We try three sources in order:

      1. A UDP socket "connect" to a sentinel address — the kernel picks the
         local interface without actually sending a packet, and getsockname()
         gives us its address. Fast, no subprocess, no DNS.
      2. `hostname -I`, first field (the same thing main.c uses on start).
      3. /proc/net/fib_trie, filtering out 127.x.

    If all three fail, fall back to 127.0.0.1 — which means localhost
    forwarding must work, but at least we have *something*. The reason this
    matters: the template's C code may have decided bridge_host=localhost
    because its own `hostname -I` race came up empty; our redirect page has
    to override that by embedding the real IP server-side, not trusting
    `location.hostname`."""
    # 1. UDP trick
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(0.5)
        s.connect(("10.255.255.255", 1))  # sentinel — no packet actually sent
        ip = s.getsockname()[0]
        s.close()
        if ip and not ip.startswith("127."):
            return ip
    except Exception:
        pass
    # 2. hostname -I
    try:
        out = subprocess.check_output(
            ["hostname", "-I"], stderr=subprocess.DEVNULL, timeout=2
        ).decode().strip().split()
        for ip in out:
            if ip and not ip.startswith("127."):
                return ip
    except Exception:
        pass
    # 3. /proc/net/fib_trie
    try:
        with open("/proc/net/fib_trie") as f:
            prev = ""
            for line in f:
                if "32 host LOCAL" in line:
                    parts = prev.strip().split()
                    if parts and not parts[-1].startswith("127."):
                        return parts[-1]
                prev = line
    except Exception:
        pass
    return "127.0.0.1"


# Resolved once at startup — eth0 doesn't change during a session
DISTRO_IP = get_distro_ip()


def launch_start_if_needed():
    if is_port_up(APP_PORT):
        sys.stderr.write(f"[bridge] websockify already up on {APP_PORT}, skipping start.sh\n")
        return
    if not os.path.exists(START_SCRIPT):
        sys.stderr.write(f"[bridge] {START_SCRIPT} missing — cannot start services\n")
        return
    sys.stderr.write(f"[bridge] launching {START_SCRIPT}\n")
    subprocess.Popen(
        [START_SCRIPT],
        start_new_session=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def build_redirect_html():
    """Redirect to the UI through the host that successfully reached us.

    Current launchers use localhost, which is required by WSL2 mirrored
    networking. Older launchers use the distro's NAT address. If localhost
    forwarding is unavailable in an older NAT setup, retry the resolved
    distro address as a compatibility fallback.
    """
    fallback = f"http://{DISTRO_IP}:{APP_PORT}/"
    html = (
        "<!DOCTYPE html>\n"
        "<html><head><meta charset='utf-8'><title>Brave</title>\n"
        "<style>html,body{margin:0;height:100%;background:#0b0b0e;color:#888;"
        "font:14px -apple-system,sans-serif;display:flex;align-items:center;"
        "justify-content:center}</style></head>\n"
        "<body>Loading Brave&hellip;\n"
        "<script>\n"
        f"(function(){{ var primary='http://'+(window.location.hostname||'127.0.0.1')+':{APP_PORT}/';\n"
        f"  var fallback={fallback!r}; var tries=0;\n"
        "  function probe(){ var target=(tries<30||fallback===primary||tries%2===0)?primary:fallback; "
        "fetch(target,{mode:'no-cors',cache:'no-store'})"
        ".then(function(){window.location.replace(target);}).catch(function(){ tries++; "
        "if(tries>120){window.location.replace(primary);return;} setTimeout(probe,500);}); }\n"
        "  probe();\n"
        "})();\n"
        "</script></body></html>\n"
    )
    return html.encode("utf-8")


_REDIRECT_HTML = build_redirect_html()


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "BraveBridge/1"

    def _send(self, code, body=b"", ctype="text/plain"):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_GET(self):
        if self.path == "/api/status":
            if is_port_up(APP_PORT):
                return self._send(200, b"ok")
            return self._send(503, b"starting")
        # Everything else — serve the tiny JS redirect page
        return self._send(200, _REDIRECT_HTML, "text/html; charset=utf-8")

    def log_message(self, fmt, *args):
        sys.stderr.write(f"[bridge] {fmt % args}\n")


def shutdown_and_exit(signum, _frame):
    sys.stderr.write(f"[bridge] signal {signum}, running {STOP_SCRIPT}\n")
    try:
        subprocess.Popen(
            [STOP_SCRIPT],
            start_new_session=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    except Exception as e:
        sys.stderr.write(f"[bridge] failed to spawn stop.sh: {e}\n")
    time.sleep(0.5)
    os._exit(0)


def main():
    signal.signal(signal.SIGTERM, shutdown_and_exit)
    signal.signal(signal.SIGINT, shutdown_and_exit)

    launch_start_if_needed()

    httpd = http.server.ThreadingHTTPServer(("0.0.0.0", BRIDGE_PORT), Handler)
    sys.stderr.write(
        f"[bridge] listening on 0.0.0.0:{BRIDGE_PORT}; UI port {APP_PORT}, fallback {DISTRO_IP}\n"
    )
    sys.stderr.flush()
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        shutdown_and_exit(signal.SIGINT, None)


if __name__ == "__main__":
    main()
