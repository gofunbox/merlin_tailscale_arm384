var tailscaleRouteBusy = false;

function tailscaleParseIpv4(ip) {
    if (typeof ip !== "string") return null;
    var parts = ip.trim().split(".");
    if (parts.length !== 4) return null;
    var nums = [];
    for (var i = 0; i < 4; i++) {
        if (!/^\d{1,3}$/.test(parts[i])) return null;
        var n = parseInt(parts[i], 10);
        if (n < 0 || n > 255) return null;
        nums.push(n);
    }
    return nums;
}

function tailscaleComputeLanCidr(ip, netmask) {
    var ipNums = tailscaleParseIpv4(ip);
    var maskNums = tailscaleParseIpv4(netmask || "255.255.255.0");
    if (!ipNums || !maskNums) return "";
    var maskInt = ((maskNums[0] << 24) | (maskNums[1] << 16) | (maskNums[2] << 8) | maskNums[3]) >>> 0;
    var prefix = 0;
    var seenZero = false;
    for (var b = 31; b >= 0; b--) {
        var bit = (maskInt >>> b) & 1;
        if (bit === 1) {
            if (seenZero) return "";
            prefix++;
        } else {
            seenZero = true;
        }
    }
    var netParts = [];
    for (var i = 0; i < 4; i++) {
        netParts.push(ipNums[i] & maskNums[i]);
    }
    return netParts.join(".") + "/" + prefix;
}

function tailscaleCanonicalizeCidr(raw, allowDefault) {
    var s = String(raw || "").trim();
    var m = /^(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})\/(\d{1,2})$/.exec(s);
    if (!m) return null;
    var octs = tailscaleParseIpv4(m[1]);
    var prefix = parseInt(m[2], 10);
    if (!octs || prefix < 0 || prefix > 32) return null;
    var rem = prefix;
    var masked = [];
    for (var i = 0; i < 4; i++) {
        var mask = 0;
        if (rem >= 8) {
            mask = 255;
            rem -= 8;
        } else if (rem > 0) {
            mask = (255 << (8 - rem)) & 255;
            rem = 0;
        }
        masked.push(octs[i] & mask);
    }
    var out = masked.join(".") + "/" + prefix;
    if (!allowDefault && out === "0.0.0.0/0") return "ERR_DEFAULT";
    return out;
}

function tailscaleValidateCidrList(raw, allowDefault, label) {
    var tokens = String(raw || "").split(/[,;\s]+/);
    var out = [];
    var seen = {};
    for (var i = 0; i < tokens.length; i++) {
        var t = tokens[i].trim();
        if (!t) continue;
        var canon = tailscaleCanonicalizeCidr(t, allowDefault);
        if (canon === "ERR_DEFAULT") {
            return { ok: false, error: label + "不支持 0.0.0.0/0，请填写具体内网网段（如 192.168.50.0/24）。" };
        }
        if (!canon) {
            return { ok: false, error: label + "格式无效：" + t + "（请使用 IPv4 CIDR，如 192.168.50.0/24）。" };
        }
        if (!seen[canon]) {
            seen[canon] = true;
            out.push(canon);
        }
    }
    return { ok: true, value: out.join(",") };
}

function tailscaleRouteSetMessage(message) {
    var el = document.getElementById("tailscale_route_status");
    if (el) el.textContent = message || "";
}

function tailscaleRouteInitFromDbus() {
    var en = document.getElementById("tailscale_route_enable");
    var adv = document.getElementById("tailscale_advertise_routes");
    var acc = document.getElementById("tailscale_accept_routes");
    var ext = document.getElementById("tailscale_extra_routes");
    var masq = document.getElementById("tailscale_lan_masquerade");
    if (!en || !adv || !acc || !ext || !masq) return;
    en.checked = dbus["tailscale_route_enable"] === "1";
    adv.value = dbus["tailscale_advertise_routes"] || "";
    acc.checked = dbus["tailscale_accept_routes"] === "1";
    ext.value = dbus["tailscale_extra_routes"] || "";
    masq.checked = dbus["tailscale_lan_masquerade"] !== "0";
    tailscaleRouteToggleFields();
}

function tailscaleRouteToggleFields() {
    var en = document.getElementById("tailscale_route_enable");
    var enabled = !!(en && en.checked);
    var ids = [
        "tailscale_advertise_routes",
        "tailscale_fill_lan_btn",
        "tailscale_accept_routes",
        "tailscale_extra_routes",
        "tailscale_lan_masquerade"
    ];
    for (var i = 0; i < ids.length; i++) {
        var el = document.getElementById(ids[i]);
        if (el) el.disabled = !enabled;
    }
}

function tailscaleRouteFillLan() {
    var cidr = tailscaleComputeLanCidr(
        typeof lan_ipaddr !== "undefined" ? lan_ipaddr : "",
        typeof lan_netmask !== "undefined" ? lan_netmask : "255.255.255.0"
    );
    if (!cidr) {
        tailscaleRouteSetMessage("无法自动识别路由器局域网网段，请手动填写（例如 192.168.50.0/24）。");
        return;
    }
    var adv = document.getElementById("tailscale_advertise_routes");
    if (!adv) return;
    var existing = adv.value.trim();
    var combined = existing ? (existing + "," + cidr) : cidr;
    var res = tailscaleValidateCidrList(combined, true, "宣告本地子网");
    adv.value = res.ok ? res.value : cidr;
    tailscaleRouteSetMessage("已填入本机局域网网段：" + cidr + "，点击“保存并应用子网路由”生效。");
}

function tailscaleRouteRender(data) {
    var lines = [];
    var enabled = data.route_enable === "1";
    lines.push("子网路由开关：" + (enabled ? "已开启" : "已关闭"));
    lines.push("当前已宣告子网：" + (data.prefs_advertise_routes || "无"));
    lines.push("接受远端路由（RouteAll）：" + (data.prefs_route_all ? "已开启" : "已关闭"));
    lines.push("手动静态路由：" + (data.applied_extra_routes || "无"));
    lines.push("局域网直通转发（" + (data.lan_if || "br0") + " ↔ tailscale0）：" + (data.firewall_masquerade ? "已生效" : "未开启"));
    if (data.active_routes) {
        lines.push("tailscale0 活跃路由：" + data.active_routes);
    }
    if (enabled && data.prefs_advertise_routes) {
        lines.push("提示：首次宣告或修改网段后，请到 Admin console → Machines → Edit route settings 勾选批准对应网段。");
    }
    tailscaleRouteSetMessage(lines.join("\n"));
}

function tailscaleRouteSetButtonsDisabled(disabled) {
    var applyBtn = document.getElementById("tailscale_route_apply");
    var refreshBtn = document.getElementById("tailscale_route_refresh");
    if (applyBtn) applyBtn.disabled = disabled;
    if (refreshBtn) refreshBtn.disabled = disabled;
}

function tailscaleRouteSend(action, fields, quiet) {
    if (tailscaleRouteBusy) return;
    if (dbus["tailscale_enable"] !== "1") {
        if (!quiet) tailscaleRouteSetMessage("请先打开 Tailscale 插件总开关。");
        return;
    }
    tailscaleRouteBusy = true;
    tailscaleRouteSetButtonsDisabled(true);
    if (!quiet && action === "apply") {
        tailscaleRouteSetMessage("正在应用子网路由配置，请稍候...");
    }
    $.ajax({
        type: "POST",
        url: "/_api/",
        cache: false,
        timeout: 25000,
        dataType: "json",
        contentType: "application/json",
        data: JSON.stringify({
            id: Math.floor(Math.random() * 100000000),
            method: "tailscale_route.sh",
            params: [action],
            fields: fields || ""
        }),
        success: function(response) {
            try {
                var parts = String(response.result || "").split("@@");
                if (parts.length !== 2 || !/^(ok|error)$/.test(parts[0])) {
                    throw new Error("invalid response");
                }
                var payload = Base64.decode(parts[1]);
                if (parts[0] === "error") {
                    if (!quiet) tailscaleRouteSetMessage("操作失败：" + payload);
                    return;
                }
                var data = JSON.parse(payload);
                dbus["tailscale_route_enable"] = data.route_enable;
                dbus["tailscale_advertise_routes"] = data.advertise_routes;
                dbus["tailscale_accept_routes"] = data.accept_routes;
                dbus["tailscale_extra_routes"] = data.extra_routes;
                dbus["tailscale_lan_masquerade"] = data.lan_masquerade;
                if (action === "apply") {
                    var adv = document.getElementById("tailscale_advertise_routes");
                    var ext = document.getElementById("tailscale_extra_routes");
                    if (adv) adv.value = data.advertise_routes || "";
                    if (ext) ext.value = data.extra_routes || "";
                }
                tailscaleRouteRender(data);
            } catch (e) {
                if (!quiet) tailscaleRouteSetMessage("子网路由接口返回异常，请确认已安装新版插件并刷新页面。");
            }
        },
        error: function() {
            if (!quiet) tailscaleRouteSetMessage("请求子网路由接口失败或超时，请查看插件运行状态。");
        },
        complete: function() {
            tailscaleRouteBusy = false;
            tailscaleRouteSetButtonsDisabled(false);
        }
    });
}

function tailscaleRouteRefresh() {
    tailscaleRouteSend("status", "", false);
}

function tailscaleRouteApply(quiet) {
    var en = document.getElementById("tailscale_route_enable");
    var adv = document.getElementById("tailscale_advertise_routes");
    var acc = document.getElementById("tailscale_accept_routes");
    var ext = document.getElementById("tailscale_extra_routes");
    var masq = document.getElementById("tailscale_lan_masquerade");
    var routeEnable = en && en.checked ? "1" : "0";
    var advValue = adv ? adv.value : "";
    var extValue = ext ? ext.value : "";

    if (routeEnable === "1") {
        var advCheck = tailscaleValidateCidrList(advValue, true, "宣告本地子网");
        if (!advCheck.ok) {
            tailscaleRouteSetMessage(advCheck.error);
            return;
        }
        var extCheck = tailscaleValidateCidrList(extValue, false, "手动静态路由");
        if (!extCheck.ok) {
            tailscaleRouteSetMessage(extCheck.error);
            return;
        }
        advValue = advCheck.value;
        extValue = extCheck.value;
    }

    var fields = {
        tailscale_route_enable: routeEnable,
        tailscale_advertise_routes: advValue,
        tailscale_accept_routes: acc && acc.checked ? "1" : "0",
        tailscale_extra_routes: extValue,
        tailscale_lan_masquerade: masq && masq.checked ? "1" : "0"
    };
    tailscaleRouteSend("apply", fields, !!quiet);
}
