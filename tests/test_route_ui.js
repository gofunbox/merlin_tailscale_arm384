const assert = require('assert').strict;
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const elements = {};
const requests = [];
const context = {
  document: {
    getElementById(id) {
      if (!elements[id]) {
        elements[id] = {
          style: {},
          value: '',
          checked: false,
          disabled: false,
          textContent: ''
        };
      }
      return elements[id];
    }
  },
  dbus: {
    tailscale_enable: '1',
    tailscale_route_enable: '0',
    tailscale_advertise_routes: '',
    tailscale_accept_routes: '0',
    tailscale_extra_routes: '',
    tailscale_lan_masquerade: '1'
  },
  lan_ipaddr: '192.168.60.1',
  lan_netmask: '255.255.255.0',
  Base64: { decode: value => Buffer.from(value, 'base64').toString('utf8') },
  $: { ajax: options => requests.push(options) }
};

vm.createContext(context);
vm.runInContext(
  fs.readFileSync(path.join(__dirname, '../tailscale/res/tailscale_route.js'), 'utf8'),
  context
);

// 1. LAN CIDR auto computation (zero hardcoded subnets)
assert.equal(context.tailscaleComputeLanCidr('192.168.60.1', '255.255.255.0'), '192.168.60.0/24');
assert.equal(context.tailscaleComputeLanCidr('10.1.5.1', '255.255.254.0'), '10.1.4.0/23');
assert.equal(context.tailscaleComputeLanCidr('bad-ip', '255.255.255.0'), '');

// 2. Init from dbus & toggle fields
context.tailscaleRouteInitFromDbus();
assert.equal(elements.tailscale_route_enable.checked, false);
assert.equal(elements.tailscale_advertise_routes.disabled, true);
assert.equal(elements.tailscale_lan_masquerade.checked, true);

elements.tailscale_route_enable.checked = true;
context.tailscaleRouteToggleFields();
assert.equal(elements.tailscale_advertise_routes.disabled, false);

// 3. Fill LAN CIDR button without duplicating
context.tailscaleRouteFillLan();
assert.equal(elements.tailscale_advertise_routes.value, '192.168.60.0/24');
context.tailscaleRouteFillLan();
assert.equal(elements.tailscale_advertise_routes.value, '192.168.60.0/24');

// 4. Reject invalid CIDR client-side without AJAX
elements.tailscale_extra_routes.value = '0.0.0.0/0';
context.tailscaleRouteApply();
assert.equal(requests.length, 0);
assert.ok(elements.tailscale_route_status.textContent.includes('0.0.0.0/0'));

// 5. Valid apply sends normalized payload and prevents duplicate concurrent calls
elements.tailscale_advertise_routes.value = '192.168.60.1/24';
elements.tailscale_extra_routes.value = '192.168.50.204/24';
elements.tailscale_accept_routes.checked = false;
elements.tailscale_lan_masquerade.checked = true;
context.tailscaleRouteApply();
context.tailscaleRouteApply();
assert.equal(requests.length, 1);
const reqBody = JSON.parse(requests[0].data);
assert.equal(reqBody.method, 'tailscale_route.sh');
assert.deepEqual(reqBody.params, ['apply']);
assert.equal(reqBody.fields.tailscale_route_enable, '1');
assert.equal(reqBody.fields.tailscale_advertise_routes, '192.168.60.0/24');
assert.equal(reqBody.fields.tailscale_extra_routes, '192.168.50.0/24');
assert.equal(reqBody.fields.tailscale_lan_masquerade, '1');

// 6. Safe text rendering (no HTML injection)
requests[0].success({
  result: 'ok@@' + Buffer.from(JSON.stringify({
    route_enable: '1',
    advertise_routes: '192.168.60.0/24',
    accept_routes: '0',
    extra_routes: '192.168.50.0/24',
    lan_masquerade: '1',
    applied_extra_routes: '192.168.50.0/24',
    prefs_advertise_routes: '192.168.60.0/24',
    prefs_route_all: false,
    firewall_masquerade: 1,
    lan_if: 'br0',
    active_routes: '<script>alert(1)</script>'
  })).toString('base64')
});
requests[0].complete();
assert.equal(context.dbus.tailscale_route_enable, '1');
assert.ok(elements.tailscale_route_status.textContent.includes('192.168.60.0/24'));
assert.ok(elements.tailscale_route_status.textContent.includes('<script>alert(1)</script>'));
assert.equal(elements.tailscale_route_apply.disabled, false);

console.log('PASS: subnet route CIDR calculation, validation, request dedup, and safe rendering');
