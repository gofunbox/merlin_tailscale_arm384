#!/bin/sh

/koolshare/scripts/tailscale_config "$1"
[ -x /koolshare/scripts/tailscale_route.sh ] && /koolshare/scripts/tailscale_route.sh cli apply_firewall >/dev/null 2>&1
