import base64
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'tailscale/scripts/tailscale_route.sh'


class RouteScriptTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='merlin-route-')
        self.base = Path(self.tmp.name)
        self.mock = self.base / 'mockbin'
        self.mock.mkdir()
        self.dbus_file = self.base / 'dbus.json'
        self.dbus_file.write_text('{}')
        self.http_file = self.base / 'http_response.txt'
        self.curl_log = self.base / 'curl.log'
        self.ip_log = self.base / 'ip.log'
        self.route_log = self.base / 'route.log'
        self.ipt_log = self.base / 'iptables.log'
        self.sock = self.base / 'tailscaled.sock'
        self.sock.write_text('')

        self.base_sh = self.base / 'base.sh'
        self.base_sh.write_text(f'''#!/bin/sh
dbus() {{
    python3 -c '
import json, sys
p = "{self.dbus_file}"
d = json.load(open(p))
cmd = sys.argv[1]
if cmd == "get":
    sys.stdout.write(d.get(sys.argv[2], ""))
elif cmd == "set":
    kv = sys.argv[2]
    k, v = kv.split("=", 1)
    d[k] = v
    json.dump(d, open(p, "w"))
' "$@"
}}
http_response() {{
    printf '%s' "$1" > "{self.http_file}"
}}
''')

        self._write_mock('nvram', '''#!/bin/sh
if [ "$1" = "get" ] && [ "$2" = "lan_ifname" ]; then
    echo "br0"
fi
''')
        self._write_mock('curl', f'''#!/bin/sh
printf '%s\\n' "$*" >> "{self.curl_log}"
method="GET"
data=""
url=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -X) method="$2"; shift ;;
        -d) data="$2"; shift ;;
        http://*) url="$1" ;;
    esac
    shift
done
if [ "$method" = "PATCH" ]; then
    printf '%s' "$data" > "{self.base}/last_patch.json"
    printf '%s' "$data"
else
    if [ -f "{self.base}/last_patch.json" ]; then
        python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
d["OtherList"] = ["ignored"]
print(json.dumps(d, indent=2))
' "{self.base}/last_patch.json"
    else
        printf '{{\n  "AdvertiseRoutes": null,\n  "RouteAll": false\n}}\n'
    fi
fi
''')
        self._write_mock('ip', f'''#!/bin/sh
printf '%s\\n' "$*" >> "{self.ip_log}"
if [ "$1" = "link" ] && [ "$2" = "show" ]; then
    [ "${{MOCK_NO_TUN:-0}}" = "1" ] && exit 1
    echo "9: tailscale0: <POINTOPOINT,UP>"
    exit 0
fi
if [ "$1" = "route" ] && [ "$2" = "replace" ] && [ "${{MOCK_IP_ROUTE_FAIL:-0}}" = "1" ]; then
    echo "ip: RTNETLINK answers: Operation not supported" >&2
    exit 2
fi
if [ "$1" = "route" ] && [ "$2" = "add" ] && [ "${{MOCK_IP_ROUTE_FAIL:-0}}" = "1" ]; then
    echo "ip: RTNETLINK answers: Operation not supported" >&2
    exit 2
fi
if [ "$1" = "route" ] && [ "$2" = "show" ]; then
    [ "${{MOCK_IP_ROUTE_FAIL:-0}}" = "1" ] && exit 1
    echo "192.168.50.0/24 scope link"
    exit 0
fi
exit 0
''')
        self._write_mock('route', f'''#!/bin/sh
printf '%s\\n' "$*" >> "{self.route_log}"
if [ "$1" = "-n" ]; then
    echo "192.168.50.0    0.0.0.0         255.255.255.0   U     0      0        0 tailscale0"
    exit 0
fi
exit 0
''')
        self._write_mock('iptables', f'''#!/bin/sh
printf '%s\\n' "$*" >> "{self.ipt_log}"
case " $* " in
    *" -D "*) exit 1 ;;
    *" -S "*)
        if [ -f "{self.base}/fw_on" ]; then
            echo "-A POSTROUTING -o tailscale0 -j MASQUERADE"
        fi
        exit 0 ;;
    *" -I "*)
        touch "{self.base}/fw_on"
        exit 0 ;;
esac
exit 0
''')

    def tearDown(self):
        self.tmp.cleanup()

    def _write_mock(self, name, content):
        p = self.mock / name
        p.write_text(content)
        p.chmod(0o755)

    def set_dbus(self, updates):
        d = json.loads(self.dbus_file.read_text())
        d.update(updates)
        self.dbus_file.write_text(json.dumps(d))

    def get_dbus(self):
        return json.loads(self.dbus_file.read_text())

    def run_route(self, mode='12345', action='apply', extra_env=None):
        env = dict(
            os.environ,
            PATH=f"{self.mock}:{os.environ['PATH']}",
            TAILSCALE_BASE_SH=str(self.base_sh),
            TAILSCALE_SOCKET=str(self.sock),
            TAILSCALE_WAIT_SECS='1',
        )
        if extra_env:
            env.update(extra_env)
        if self.http_file.exists():
            self.http_file.unlink()
        proc = subprocess.run(['sh', str(SCRIPT), mode, action], env=env, capture_output=True, text=True)
        resp = None
        if self.http_file.exists():
            raw = self.http_file.read_text()
            kind, b64 = raw.split('@@', 1)
            resp = (kind, base64.b64decode(b64).decode('utf-8'))
        return proc, resp

    def test_apply_normalizes_cidrs_patches_localapi_and_sets_firewall(self):
        self.set_dbus({
            'tailscale_enable': '1',
            'tailscale_route_enable': '1',
            'tailscale_advertise_routes': '192.168.60.1/24, 10.0.1.5/23, 192.168.60.9/24',
            'tailscale_accept_routes': '1',
            'tailscale_extra_routes': '192.168.50.99/24',
            'tailscale_lan_masquerade': '1',
        })
        proc, resp = self.run_route('1001', 'apply')
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(resp[0], 'ok')
        data = json.loads(resp[1])
        self.assertEqual(data['advertise_routes'], '192.168.60.0/24,10.0.0.0/23')
        self.assertEqual(data['prefs_advertise_routes'], '192.168.60.0/24,10.0.0.0/23')
        self.assertEqual(data['extra_routes'], '192.168.50.0/24')
        self.assertEqual(data['applied_extra_routes'], '192.168.50.0/24')
        self.assertTrue(data['prefs_route_all'])
        self.assertEqual(data['firewall_masquerade'], 1)

        patch = json.loads((self.base / 'last_patch.json').read_text())
        self.assertEqual(patch, {
            'AdvertiseRoutes': ['192.168.60.0/24', '10.0.0.0/23'],
            'AdvertiseRoutesSet': True,
            'RouteAll': True,
            'RouteAllSet': True,
        })
        ip_cmds = self.ip_log.read_text().splitlines()
        self.assertIn('route replace 192.168.50.0/24 dev tailscale0', ip_cmds)
        ipt_cmds = self.ipt_log.read_text().splitlines()
        self.assertIn('-I FORWARD -i br0 -o tailscale0 -j ACCEPT', ipt_cmds)
        self.assertIn('-I FORWARD -i tailscale0 -o br0 -j ACCEPT', ipt_cmds)
        self.assertIn('-t nat -I POSTROUTING -o tailscale0 -j MASQUERADE', ipt_cmds)
        self.assertIn('-t nat -I POSTROUTING -s 100.64.0.0/10 -o br0 -j MASQUERADE', ipt_cmds)

    def test_update_and_disable_cleans_stale_static_routes_and_prefs(self):
        self.set_dbus({
            'tailscale_enable': '1',
            'tailscale_route_enable': '1',
            'tailscale_advertise_routes': '192.168.60.0/24',
            'tailscale_accept_routes': '0',
            'tailscale_extra_routes': '192.168.50.0/24,10.10.0.0/16',
            'tailscale_lan_masquerade': '1',
        })
        proc, resp = self.run_route('1001', 'apply')
        self.assertEqual(resp[0], 'ok')

        # Remove 10.10.0.0/16 from extra routes
        self.ip_log.write_text('')
        self.set_dbus({'tailscale_extra_routes': '192.168.50.0/24'})
        proc, resp = self.run_route('1002', 'apply')
        self.assertEqual(resp[0], 'ok')
        ip_cmds = self.ip_log.read_text().splitlines()
        self.assertIn('route del 10.10.0.0/16 dev tailscale0', ip_cmds)
        self.assertEqual(self.get_dbus()['tailscale_applied_extra_routes'], '192.168.50.0/24')

        # Disable subnet routing completely
        self.ip_log.write_text('')
        self.set_dbus({'tailscale_route_enable': '0'})
        proc, resp = self.run_route('1003', 'apply')
        self.assertEqual(resp[0], 'ok')
        patch = json.loads((self.base / 'last_patch.json').read_text())
        self.assertEqual(patch['AdvertiseRoutes'], [])
        self.assertEqual(patch['RouteAll'], False)
        self.assertIn('route del 192.168.50.0/24 dev tailscale0', self.ip_log.read_text().splitlines())
        self.assertEqual(self.get_dbus()['tailscale_applied_extra_routes'], '')

    def test_rejects_invalid_or_unsafe_cidrs(self):
        bad_cases = [
            ('999.1.1.1/24', ''),
            ('192.168.1.0/33', ''),
            ('192.168.1.0/24;touch /tmp/pwn', ''),
            ('*', ''),
            ('', '0.0.0.0/0'),
        ]
        for adv, ext in bad_cases:
            self.set_dbus({
                'tailscale_enable': '1',
                'tailscale_route_enable': '1',
                'tailscale_advertise_routes': adv,
                'tailscale_extra_routes': ext,
            })
            proc, resp = self.run_route('2001', 'apply')
            self.assertEqual(proc.returncode, 0)
            self.assertEqual(resp[0], 'error', f'Expected error for adv={adv!r}, ext={ext!r}')
            self.assertFalse(self.curl_log.exists(), f'curl should not run on invalid input adv={adv!r} ext={ext!r}')

    def test_busybox_route_fallback_when_ip_route_unsupported(self):
        self.set_dbus({
            'tailscale_enable': '1',
            'tailscale_route_enable': '1',
            'tailscale_advertise_routes': '192.168.60.0/24',
            'tailscale_accept_routes': '0',
            'tailscale_extra_routes': '192.168.50.0/24',
            'tailscale_lan_masquerade': '1',
        })
        proc, resp = self.run_route('3001', 'apply', extra_env={'MOCK_IP_ROUTE_FAIL': '1'})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(resp[0], 'ok', resp)
        data = json.loads(resp[1])
        self.assertEqual(data['prefs_advertise_routes'], '192.168.60.0/24')
        self.assertEqual(data['applied_extra_routes'], '192.168.50.0/24')
        self.assertIn('192.168.50.0/255.255.255.0', data['active_routes'])
        route_cmds = self.route_log.read_text().splitlines()
        self.assertIn('add -net 192.168.50.0 netmask 255.255.255.0 dev tailscale0', route_cmds)


if __name__ == '__main__':
    unittest.main()
