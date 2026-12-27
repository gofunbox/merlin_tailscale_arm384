#!/bin/sh

/koolshare/scripts/tailscale_config "$1"
case "$1" in
	start|restart)
		[ -x /koolshare/scripts/tailscale_route.sh ] && /koolshare/scripts/tailscale_route.sh cli apply_silent >/dev/null 2>&1 &
		;;
	stop)
		[ -x /koolshare/scripts/tailscale_route.sh ] && /koolshare/scripts/tailscale_route.sh cli clear >/dev/null 2>&1
		;;
esac
