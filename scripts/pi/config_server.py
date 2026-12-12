#!/usr/bin/env python3
"""SailinGrace Pi — config interface for the discovery / bring-up phase.

A tiny stdlib-only web app you open from a laptop to set the Pi up when
you don't yet know how it connects to the boat: scan + join a WiFi, run
signal discovery, see what's live, and wire the relay to it. Once it's
configured the Pi runs headless; this is only for setup.

It serves on 0.0.0.0:8080 so it's reachable however you plug in — over
the Pi's own WiFi AP, over ethernet, or over a USB link — and it just
shells out to the tools that already exist:

    scripts/discover_signals.py   scan / capture / apply
    scripts/pi/join_wifi.sh       --scan / join

No routing/weather code, no extra dependencies (Python stdlib only).
Run by `sailingrace-config.service` as root so it can drive nmcli,
systemctl, and can0.

Access: the USB-C cable and the Pi itself are trusted — a physical cable is
the credential. "On the cable" means the request was addressed to the Pi's
gadget address (10.55.0.1, only on usb0) from 10.55.0.0/24; a peer merely
claiming a 10.55.0.x source address on WiFi doesn't qualify. From any other network (boat WiFi, the
Pi's AP, ethernet) the API needs the setup token, which setup_pi.sh writes
to /etc/sailingrace/config-token and prints at the end; the page asks for
it once. CONFIG_TOKEN overrides the file. If neither exists, only the
cable and localhost can use the API.

    sudo python3 scripts/pi/config_server.py            # :8080
    CONFIG_PORT=9000 python3 scripts/pi/config_server.py
"""

from __future__ import annotations

import hmac
import ipaddress
import json
import os
import socket
import subprocess
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

REPO_ROOT = Path(__file__).resolve().parents[2]
VENV_PY = REPO_ROOT / ".venv" / "bin" / "python"
PY = str(VENV_PY) if VENV_PY.exists() else "python3"
DISCOVER = str(REPO_ROOT / "scripts" / "discover_signals.py")
JOIN_WIFI = str(REPO_ROOT / "scripts" / "pi" / "join_wifi.sh")
PORT = int(os.environ.get("CONFIG_PORT", "8080"))
TOKEN_FILE = Path(os.environ.get("CONFIG_TOKEN_FILE", "/etc/sailingrace/config-token"))
# No token needed for (a) loopback peers, or (b) requests that arrive on the
# USB-C gadget link — identified by the Pi-side address they were sent TO
# (10.55.0.1, only configured on usb0), not by the peer's source address,
# which anyone on the boat WiFi could simply set to 10.55.0.x.
TRUSTED_LOCAL_ADDRS = {a.strip() for a in
                       os.environ.get("CONFIG_TRUSTED_LOCAL_ADDRS", "10.55.0.1").split(",")
                       if a.strip()}
USB_NET = ipaddress.ip_network(os.environ.get("CONFIG_USB_NET", "10.55.0.0/24"))
MAX_BODY = 64 * 1024



def _login_home() -> Path:
    """Home of the login user, even when started with sudo (root's $HOME is
    /root). The systemd unit sets LOG_DIR / SIGNALK_NODE_SETTINGS
    explicitly; this is the default for a manual `sudo python3 …` run."""
    user = os.environ.get("SUDO_USER")
    if user and user != "root":
        try:
            import pwd
            return Path(pwd.getpwnam(user).pw_dir)
        except (KeyError, ImportError):
            pass
    return Path.home()


LOG_DIR = os.environ.get("LOG_DIR", str(_login_home() / "sailingrace-logs"))
# One scan / capture / apply / join at a time: they bind the same ports and
# reconfigure the same services.
JOB_LOCK = threading.Lock()


def _load_token() -> str:
    tok = os.environ.get("CONFIG_TOKEN", "").strip()
    if tok:
        return tok
    try:
        return TOKEN_FILE.read_text().strip()
    except OSError:
        return ""


TOKEN = _load_token()
# Where signalk-server keeps its settings — so `apply` writes the right file
# even though this server runs as root (whose $HOME is /root).
SIGNALK_SETTINGS = os.environ.get(
    "SIGNALK_NODE_SETTINGS", str(_login_home() / ".signalk" / "settings.json"))

PAGE = """<!doctype html><html><head><meta charset=utf-8>
<meta name=viewport content="width=device-width,initial-scale=1">
<title>SailinGrace Pi — setup</title>
<style>
 body{font:15px/1.5 system-ui,sans-serif;max-width:720px;margin:1.5rem auto;padding:0 1rem;color:#10243e}
 h1{font-size:1.3rem} h2{font-size:1.05rem;margin-top:1.6rem;border-bottom:1px solid #d8e0ea;padding-bottom:.3rem}
 button{font:inherit;padding:.45rem .9rem;border:1px solid #2a6;border-radius:7px;background:#2a6;color:#fff;cursor:pointer}
 button.sec{background:#fff;color:#2a6}
 button:disabled{opacity:.55;cursor:wait}
 input,select{font:inherit;padding:.4rem;border:1px solid #b8c4d2;border-radius:6px}
 pre{background:#0d1b2a;color:#cfe;padding:.7rem;border-radius:7px;overflow:auto;white-space:pre-wrap;font-size:13px}
 .row{display:flex;gap:.5rem;flex-wrap:wrap;align-items:center;margin:.5rem 0}
 .ok{color:#1a7} .bad{color:#c33} small{color:#5a6b80}
</style></head><body>
<h1>⛵ SailinGrace Pi — setup</h1>
<div id=status><em>loading status…</em></div>

<h2>1 · Join the boat WiFi</h2>
<small>Do this over an ethernet/USB link so the WiFi radio is free to join the boat network.</small>
<div class=row><button class=sec onclick=run(this,scanWifi)>Scan networks</button></div>
<div id=wifilist></div>
<div class=row>
  <input id=ssid placeholder="SSID"> <input id=pw type=password placeholder="password">
  <button onclick=run(this,joinWifi)>Join</button> <span id=joinres></span>
</div>

<h2>2 · Discover live signals</h2>
<div class=row>
  <label><input type=checkbox id=sweep> sweep subnet (find Expedition TCP)</label>
  <button onclick=run(this,discover)>Scan channels</button>
  <button class=sec onclick=run(this,capture)>Capture for parsing</button>
</div>
<div id=sources></div>

<h2>3 · Wire the relay</h2>
<div class=row>
  <select id=source></select>
  <button onclick=run(this,apply_)>Apply &amp; verify</button>
</div>
<pre id=log>—</pre>

<script>
const esc = s => String(s??'').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
let tok=''; try{tok=sessionStorage.getItem('sg-token')||''}catch(e){}
const log = (t)=>document.getElementById('log').textContent = (typeof t==='string'?t:JSON.stringify(t,null,2));
async function call(p,opt){
  for(;;){
    const r=await fetch(p,{...opt,headers:{...(opt&&opt.headers),'X-Config-Token':tok}});
    if(r.status!==401) return r.json();
    const t=prompt('Setup token (printed at the end of setup_pi.sh; sudo cat /etc/sailingrace/config-token). Not needed over the USB-C cable.');
    if(!t) throw new Error('token required');
    tok=t.trim(); try{sessionStorage.setItem('sg-token',tok)}catch(e){}
  }
}
// Grey the button out while its request runs; the log box is far below.
async function run(b,f){const t=b.textContent;b.disabled=true;b.textContent=t+' …';
  try{await f()}catch(e){log(String(e))}finally{b.disabled=false;b.textContent=t}}
const jget = p => call(p,{});
const jpost = (p,b) => call(p,{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify(b||{})});

async function status(){
  try{const s=await jget('/api/status');
    document.getElementById('status').innerHTML =
      `<div>WiFi: <b>${esc(s.wifi)||'—'}</b> · relay source: <b class="${s.relay?'ok':'bad'}">${esc(s.relay)||'none'}</b></div>`+
      `<div><small>reach this Pi at: ${(s.urls||[]).map(esc).join(' · ')||'—'}</small></div>`;
  }catch(e){document.getElementById('status').textContent='status error'}
}
async function scanWifi(){log('scanning WiFi…');const r=await jget('/api/wifi/scan');
  const list=document.getElementById('wifilist');list.innerHTML='';
  (r.networks||[]).forEach(n=>{
    const row=document.createElement('div');row.className='row';
    const b=document.createElement('button');b.className='sec';b.textContent=n.ssid;
    b.onclick=()=>{document.getElementById('ssid').value=n.ssid};
    const sm=document.createElement('small');sm.textContent=`${n.signal}% ${n.security}`;
    row.append(b,' ',sm);list.appendChild(row);});
  log(r);}
async function joinWifi(){const res=document.getElementById('joinres');
  res.className='';res.textContent='joining (up to ~90s)…';log('joining…');
  const r=await jpost('/api/wifi/join',{ssid:ssid.value,password:pw.value});log(r);
  res.className=r.ok?'ok':'bad';res.textContent=r.ok?'✓ joined':'✗ '+(r.error||'not joined — see the log below');status();}
async function discover(){log('scanning channels (can take ~20s)…');
  const r=await jget('/api/discover?sweep='+(sweep.checked?1:0));
  const sel=document.getElementById('source');sel.innerHTML='';
  (r.results||[]).filter(x=>x.live&&x.transport!=='signalk').forEach(x=>{
    const o=document.createElement('option');o.value=x.channel;o.textContent=x.relayed?`${x.channel} (already relayed)`:`${x.channel} (${x.protocol}, ${x.rate_hz}/s)`;sel.appendChild(o);});
  document.getElementById('sources').innerHTML =
    (r.results||[]).map(x=>`<div class="${x.live?'ok':''}">${x.live?'●':'○'} ${esc(x.channel)} — ${esc(x.protocol)||'—'} ${x.relayed?'already relayed by signalk-server':(x.rate_hz?esc(x.rate_hz)+'/s':'')}${x.error?' · '+esc(x.error):''}</div>`).join('');
  log(r);}
async function capture(){log('capturing…');const r=await jpost('/api/capture',{});log(r);}
async function apply_(){const s=document.getElementById('source').value;
  if(!s){log('pick a source first');return}
  log('applying '+s+' and verifying (up to ~30s)…');
  const r=await jpost('/api/apply',{source:s});log(r);status();}
status();
</script></body></html>"""


def _run(cmd, env_extra=None, timeout=90):
    env = dict(os.environ)
    if env_extra:
        env.update(env_extra)
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return 124, "", "timed out"
    except Exception as e:  # noqa: BLE001
        return 1, "", str(e)


def _wifi_scan():
    rc, out, _ = _run(["nmcli", "-t", "-f", "SSID,SIGNAL,SECURITY", "device", "wifi", "list"], timeout=20)
    nets, seen = [], set()
    for line in out.splitlines():
        parts = line.split(":")
        ssid = parts[0].strip()
        if not ssid or ssid in seen:
            continue
        seen.add(ssid)
        nets.append({"ssid": ssid,
                     "signal": parts[1] if len(parts) > 1 else "",
                     "security": parts[2] if len(parts) > 2 else ""})
    return nets


def _status():
    rc, ssid, _ = _run(["iwgetid", "-r"], timeout=5)
    relay = None
    try:
        s = json.loads(Path(SIGNALK_SETTINGS).read_text())
        for p in s.get("pipedProviders", []):
            if str(p.get("id", "")).startswith("sg-") and p.get("enabled"):
                relay = p["id"]
    except Exception:  # noqa: BLE001
        pass
    rc, out, _ = _run(["ip", "-4", "-o", "addr", "show"], timeout=5)
    urls = []
    for line in out.splitlines():
        f = line.split()
        if len(f) >= 4 and not f[1].startswith("lo"):
            ip = f[3].split("/")[0]
            urls.append(f"http://{ip}:{PORT}")
    return {"wifi": ssid.strip(), "relay": relay, "urls": urls}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):  # quiet
        pass

    def _trusted_peer(self) -> bool:
        def _ip(a):
            ip = ipaddress.ip_address(a)
            return ip.ipv4_mapped or ip if ip.version == 6 else ip
        try:
            peer = _ip(self.client_address[0])
            local = _ip(self.connection.getsockname()[0])
        except (ValueError, OSError):
            return False
        if peer.is_loopback:
            return True
        # Must both arrive on the gadget's own address AND come from its
        # subnet: a spoofed 10.55.0.x peer on WiFi hits the WiFi address.
        return str(local) in TRUSTED_LOCAL_ADDRS and peer in USB_NET

    def _host_ok(self) -> bool:
        """Refuse DNS-rebinding: only IP literals, localhost, *.local or
        this Pi's hostname may be in the Host header."""
        host = (self.headers.get("Host") or "").strip().lower()
        if host.startswith("["):
            host = host[1:].split("]")[0]
        elif host.count(":") == 1:
            host = host.split(":")[0]
        try:
            ipaddress.ip_address(host)
            return True
        except ValueError:
            pass
        name = socket.gethostname().lower()
        return host in ("localhost", name, f"{name}.local") or host.endswith(".local")

    def _auth(self) -> int:
        """0 if allowed, else the HTTP status to refuse with. The token comes
        in a custom header, so a cross-site page can't forge an API call
        (custom headers force a CORS preflight, which is never granted)."""
        if not self._host_ok():
            return 403
        sent = self.headers.get("X-Config-Token")
        if sent is None:
            return 401
        if self._trusted_peer():
            return 0
        if TOKEN and hmac.compare_digest(sent.encode(), TOKEN.encode()):
            return 0
        return 401

    def _send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else (
            json.dumps(body).encode() if ctype == "application/json" else body.encode())
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = urlparse(self.path).path
        qs = parse_qs(urlparse(self.path).query)
        if path == "/":
            if not self._host_ok():
                return self._send(403, {"error": "bad host"})
            return self._send(200, PAGE, "text/html")
        if code := self._auth():
            return self._send(code, {"error": "setup token required" if code == 401 else "bad host"})
        if path == "/api/status":
            return self._send(200, _status())
        if path == "/api/wifi/scan":
            return self._send(200, {"networks": _wifi_scan()})
        if path == "/api/discover":
            sweep = qs.get("sweep", ["0"])[0] == "1"
            cmd = [PY, DISCOVER, "scan", "--json", "--duration", "8"] + (["--sweep"] if sweep else [])
            if not JOB_LOCK.acquire(blocking=False):
                return self._send(409, {"error": "another scan/apply/join is running — try again shortly"})
            try:
                rc, out, err = _run(cmd, env_extra={"SIGNALK_NODE_SETTINGS": SIGNALK_SETTINGS},
                                    timeout=120)
            finally:
                JOB_LOCK.release()
            try:
                return self._send(200, {"results": json.loads(out)})
            except json.JSONDecodeError:
                return self._send(500, {"error": err or out})
        return self._send(404, {"error": "not found"})

    def do_POST(self):
        path = urlparse(self.path).path
        if code := self._auth():
            return self._send(code, {"error": "setup token required" if code == 401 else "bad host"})
        try:
            length = int(self.headers.get("Content-Length", 0))
        except ValueError:
            return self._send(400, {"error": "bad Content-Length"})
        if not 0 <= length <= MAX_BODY:
            return self._send(413, {"error": "request too large"})
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
        except (json.JSONDecodeError, UnicodeDecodeError):
            body = {}
        if not isinstance(body, dict):
            body = {}
        if path not in ("/api/wifi/join", "/api/apply", "/api/capture"):
            return self._send(404, {"error": "not found"})
        if not JOB_LOCK.acquire(blocking=False):
            return self._send(409, {"error": "another scan/apply/join is running — try again shortly"})
        try:
            return self._post_job(path, body)
        finally:
            JOB_LOCK.release()

    def _post_job(self, path, body):
        if path == "/api/wifi/join":
            ssid, pw = body.get("ssid", ""), body.get("password", "")
            if not ssid:
                return self._send(400, {"error": "ssid required"})
            # Password via the environment, not join_wifi.sh's argv. A join
            # that fails restores the previous connection, which can take
            # ~90 s in all; don't kill it partway.
            rc, out, err = _run(["bash", JOIN_WIFI, ssid, "--password-env"],
                                env_extra={"WIFI_PASSWORD": pw}, timeout=150)
            return self._send(200, {"ok": rc == 0, "output": (out + err).strip()})
        if path == "/api/apply":
            src = body.get("source", "")
            if not src:
                return self._send(400, {"error": "source required"})
            rc, out, err = _run([PY, DISCOVER, "apply", "--source", src, "--duration", "8"],
                                env_extra={"SIGNALK_NODE_SETTINGS": SIGNALK_SETTINGS}, timeout=120)
            return self._send(200, {"ok": rc == 0, "output": (out + err).strip()})
        if path == "/api/capture":
            rc, out, err = _run([PY, DISCOVER, "capture", "--duration", "20",
                                 "--out-dir", os.path.join(LOG_DIR, "discovery")], timeout=120)
            return self._send(200, {"ok": rc == 0, "output": (out + err).strip()})
        return self._send(404, {"error": "not found"})


def main():
    srv = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"SailinGrace config UI on http://0.0.0.0:{PORT}  "
          f"(USB-C cable: open; other networks: {'setup token' if TOKEN else 'disabled, no token'})")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
