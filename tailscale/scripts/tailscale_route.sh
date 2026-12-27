#!/bin/sh
# Configurable Subnet Router & LAN forwarding helper for Koolshare Merlin ARM384/386.

PATH="${PATH}:/usr/sbin:/sbin:/usr/bin:/bin"
export PATH

BASE_SH=${TAILSCALE_BASE_SH:-/koolshare/scripts/base.sh}
[ -f "$BASE_SH" ] && . "$BASE_SH"

MODE_ID=${1:-cli}
ACTION=${2:-status}
TUN_IF=${TAILSCALE_TUN_IF:-tailscale0}
WAIT_SECS=${TAILSCALE_WAIT_SECS:-15}

is_cli() {
    [ "$MODE_ID" = "cli" ]
}

reply() {
    kind=$1
    msg=$2
    if is_cli; then
        [ "$kind" = "ok" ] && exit 0
        printf '%s\n' "$msg" >&2
        exit 1
    fi
    payload=$(printf '%s' "$msg" | base64 | tr -d '\r\n')
    http_response "${kind}@@${payload}"
    exit 0
}

get_lan_if() {
    if [ -n "${TAILSCALE_LAN_IF:-}" ]; then
        printf '%s' "$TAILSCALE_LAN_IF"
        return
    fi
    lan_if=$(nvram get lan_ifname 2>/dev/null)
    [ -n "$lan_if" ] || lan_if=br0
    printf '%s' "$lan_if"
}

find_socket() {
    if [ -n "${TAILSCALE_SOCKET:-}" ]; then
        [ -S "$TAILSCALE_SOCKET" ] || [ -f "$TAILSCALE_SOCKET" ] && {
            printf '%s' "$TAILSCALE_SOCKET"
            return 0
        }
        return 1
    fi
    for candidate in /var/run/tailscale/tailscaled.sock /var/run/tailscaled.sock \
        /tmp/tailscale/tailscaled.sock /tmp/tailscaled.sock; do
        if [ -S "$candidate" ]; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    return 1
}

wait_for_socket() {
    i=0
    while [ "$i" -lt "$WAIT_SECS" ]; do
        if find_socket >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    find_socket >/dev/null 2>&1
}

local_request() {
    sock=$1
    shift
    curl --silent --show-error --fail --noproxy '*' --max-time 8 \
        --unix-socket "$sock" "$@"
}

# Validate and canonicalize an IPv4 CIDR (e.g. 192.168.60.1/24 -> 192.168.60.0/24).
canonicalize_cidr() {
    raw=$1
    allow_default=${2:-1}
    case "$raw" in
        *[!0-9./]*) return 1 ;;
    esac
    ip=${raw%/*}
    prefix=${raw#*/}
    [ "$ip" != "$raw" ] || return 1
    [ -n "$prefix" ] || return 1
    case "$prefix" in
        *[!0-9]*) return 1 ;;
    esac
    [ "$prefix" -ge 0 ] && [ "$prefix" -le 32 ] || return 1

    old_ifs=$IFS
    IFS=.
    set -- $ip
    IFS=$old_ifs
    [ "$#" -eq 4 ] || return 1
    for oct in "$1" "$2" "$3" "$4"; do
        [ -n "$oct" ] || return 1
        case "$oct" in
            *[!0-9]*) return 1 ;;
        esac
        [ "$oct" -ge 0 ] && [ "$oct" -le 255 ] || return 1
    done

    o1=$1; o2=$2; o3=$3; o4=$4
    rem=$prefix
    res=""
    for oct in "$o1" "$o2" "$o3" "$o4"; do
        if [ "$rem" -ge 8 ]; then
            mask=255
            rem=$((rem - 8))
        elif [ "$rem" -gt 0 ]; then
            shift=$((8 - rem))
            mask=$(( (255 << shift) & 255 ))
            rem=0
        else
            mask=0
        fi
        masked=$((oct & mask))
        if [ -z "$res" ]; then
            res="$masked"
        else
            res="${res}.${masked}"
        fi
    done
    out="${res}/${prefix}"
    if [ "$allow_default" != "1" ] && [ "$out" = "0.0.0.0/0" ]; then
        return 2
    fi
    printf '%s' "$out"
    return 0
}

normalize_cidr_list() {
    raw_list=$1
    allow_default=${2:-1}
    label=${3:-CIDR}
    result=""
    set -f
    for item in $(printf '%s' "$raw_list" | tr ',;\t\r\n' '     '); do
        [ -n "$item" ] || continue
        canon=$(canonicalize_cidr "$item" "$allow_default")
        rc=$?
        if [ "$rc" -eq 2 ]; then
            set +f
            NORM_ERR="${label}不支持 0.0.0.0/0，请填写具体内网网段（如 192.168.50.0/24）。"
            return 1
        elif [ "$rc" -ne 0 ]; then
            set +f
            NORM_ERR="${label}格式无效：${item}（请使用 IPv4 CIDR，如 192.168.50.0/24）。"
            return 1
        fi
        case ",${result}," in
            *",${canon},"*) ;;
            *)
                if [ -z "$result" ]; then
                    result="$canon"
                else
                    result="${result},${canon}"
                fi
                ;;
        esac
    done
    set +f
    NORM_OUT=$result
    NORM_ERR=""
    return 0
}

csv_to_json_array() {
    csv=$1
    if [ -z "$csv" ]; then
        printf '[]'
        return
    fi
    out="["
    first=1
    old_ifs=$IFS
    IFS=,
    for item in $csv; do
        [ -n "$item" ] || continue
        if [ "$first" -eq 1 ]; then
            out="${out}\"${item}\""
            first=0
        else
            out="${out},\"${item}\""
        fi
    done
    IFS=$old_ifs
    printf '%s]' "$out"
}

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\r\n' '  '
}

clear_firewall_rules() {
    lan_if=$(get_lan_if)
    while iptables -D FORWARD -i "$lan_if" -o "$TUN_IF" -j ACCEPT 2>/dev/null; do :; done
    while iptables -D FORWARD -i "$TUN_IF" -o "$lan_if" -j ACCEPT 2>/dev/null; do :; done
    while iptables -t nat -D POSTROUTING -o "$TUN_IF" -j MASQUERADE 2>/dev/null; do :; done
    while iptables -t nat -D POSTROUTING -s 100.64.0.0/10 -o "$lan_if" -j MASQUERADE 2>/dev/null; do :; done
}

apply_firewall_rules() {
    clear_firewall_rules
    ts_en=$(dbus get tailscale_enable)
    rt_en=$(dbus get tailscale_route_enable)
    masq=$(dbus get tailscale_lan_masquerade)
    [ -n "$masq" ] || masq=1
    if [ "$ts_en" = "1" ] && [ "$rt_en" = "1" ] && [ "$masq" = "1" ]; then
        lan_if=$(get_lan_if)
        [ -w /proc/sys/net/ipv4/ip_forward ] && echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true
        iptables -I FORWARD -i "$lan_if" -o "$TUN_IF" -j ACCEPT 2>/dev/null || true
        iptables -I FORWARD -i "$TUN_IF" -o "$lan_if" -j ACCEPT 2>/dev/null || true
        iptables -t nat -I POSTROUTING -o "$TUN_IF" -j MASQUERADE 2>/dev/null || true
        iptables -t nat -I POSTROUTING -s 100.64.0.0/10 -o "$lan_if" -j MASQUERADE 2>/dev/null || true
    fi
}

cidr_to_netmask() {
    rem=$1
    res=""
    for _i in 1 2 3 4; do
        if [ "$rem" -ge 8 ]; then
            mask=255
            rem=$((rem - 8))
        elif [ "$rem" -gt 0 ]; then
            shift=$((8 - rem))
            mask=$(( (255 << shift) & 255 ))
            rem=0
        else
            mask=0
        fi
        if [ -z "$res" ]; then
            res="$mask"
        else
            res="${res}.${mask}"
        fi
    done
    printf '%s' "$res"
}

check_tun_exists() {
    ip link show "$TUN_IF" >/dev/null 2>&1 || ifconfig "$TUN_IF" >/dev/null 2>&1
}

del_kernel_route() {
    cidr=$1
    ip route del "$cidr" dev "$TUN_IF" 2>/dev/null && return 0
    net=${cidr%/*}
    prefix=${cidr#*/}
    if [ "$prefix" = "32" ]; then
        route del -host "$net" dev "$TUN_IF" 2>/dev/null || true
    else
        mask=$(cidr_to_netmask "$prefix")
        route del -net "$net" netmask "$mask" dev "$TUN_IF" 2>/dev/null || true
    fi
}

add_kernel_route() {
    cidr=$1
    ROUTE_ERR=""
    err1=$(ip route replace "$cidr" dev "$TUN_IF" 2>&1) && return 0
    ip route del "$cidr" dev "$TUN_IF" 2>/dev/null || true
    err2=$(ip route add "$cidr" dev "$TUN_IF" 2>&1) && return 0
    net=${cidr%/*}
    prefix=${cidr#*/}
    if [ "$prefix" = "32" ]; then
        route del -host "$net" dev "$TUN_IF" 2>/dev/null || true
        err3=$(route add -host "$net" dev "$TUN_IF" 2>&1) && return 0
    else
        mask=$(cidr_to_netmask "$prefix")
        route del -net "$net" netmask "$mask" dev "$TUN_IF" 2>/dev/null || true
        err3=$(route add -net "$net" netmask "$mask" dev "$TUN_IF" 2>&1) && return 0
    fi
    ROUTE_ERR="${cidr}: ${err3:-${err2:-$err1}}"
    return 1
}

get_active_routes() {
    out=$(ip route show dev "$TUN_IF" 2>/dev/null || true)
    if [ -z "$out" ]; then
        out=$(ip route 2>/dev/null | grep "dev ${TUN_IF}" || true)
    fi
    if [ -z "$out" ]; then
        out=$(route -n 2>/dev/null | awk -v dev="$TUN_IF" '$NF == dev {print $1 "/" $3}' || true)
    fi
    printf '%s' "$out" | tr '\n' ';' | sed 's/;$//'
}

clear_extra_routes() {
    prev=$(dbus get tailscale_applied_extra_routes)
    if [ -n "$prev" ]; then
        old_ifs=$IFS
        IFS=,
        for cidr in $prev; do
            [ -n "$cidr" ] || continue
            del_kernel_route "$cidr"
        done
        IFS=$old_ifs
        dbus set tailscale_applied_extra_routes=""
    fi
}

apply_extra_routes() {
    target_csv=$1
    ROUTE_ERR=""
    prev=$(dbus get tailscale_applied_extra_routes)
    if [ -n "$prev" ]; then
        old_ifs=$IFS
        IFS=,
        for cidr in $prev; do
            [ -n "$cidr" ] || continue
            case ",${target_csv}," in
                *",${cidr},"*) ;;
                *) del_kernel_route "$cidr" ;;
            esac
        done
        IFS=$old_ifs
    fi
    if [ -z "$target_csv" ]; then
        dbus set tailscale_applied_extra_routes=""
        return 0
    fi
    if ! check_tun_exists; then
        return 1
    fi
    applied=""
    failed=""
    old_ifs=$IFS
    IFS=,
    for cidr in $target_csv; do
        [ -n "$cidr" ] || continue
        if add_kernel_route "$cidr"; then
            if [ -z "$applied" ]; then
                applied="$cidr"
            else
                applied="${applied},${cidr}"
            fi
        else
            if [ -z "$failed" ]; then
                failed="$ROUTE_ERR"
            else
                failed="${failed}; ${ROUTE_ERR}"
            fi
        fi
    done
    IFS=$old_ifs
    dbus set tailscale_applied_extra_routes="$applied"
    if [ -n "$failed" ]; then
        ROUTE_ERR="$failed"
        return 2
    fi
    return 0
}

build_status_json() {
    sock=$1
    rt_en=$(dbus get tailscale_route_enable)
    [ -n "$rt_en" ] || rt_en=0
    adv_cfg=$(dbus get tailscale_advertise_routes)
    acc_cfg=$(dbus get tailscale_accept_routes)
    [ -n "$acc_cfg" ] || acc_cfg=0
    ext_cfg=$(dbus get tailscale_extra_routes)
    masq_cfg=$(dbus get tailscale_lan_masquerade)
    [ -n "$masq_cfg" ] || masq_cfg=1
    applied_ext=$(dbus get tailscale_applied_extra_routes)

    prefs_adv=""
    prefs_route_all="false"
    if [ -n "$sock" ]; then
        prefs=$(local_request "$sock" 'http://local-tailscaled.sock/localapi/v0/prefs' 2>/dev/null || true)
        if [ -n "$prefs" ]; then
            flat=$(printf '%s' "$prefs" | tr '\r\n\t' '   ')
            if printf '%s' "$flat" | grep -Eq '"RouteAll" *: *true'; then
                prefs_route_all="true"
            fi
            prefs_adv=$(printf '%s' "$flat" | sed -n 's/.*"AdvertiseRoutes" *: *\[\([^]]*\)\].*/\1/p' | tr -d '" ')
        fi
    fi

    active_routes=$(get_active_routes)
    fw_ok=0
    lan_if=$(get_lan_if)
    if iptables -t nat -S POSTROUTING 2>/dev/null | grep -q -- "-o ${TUN_IF} -j MASQUERADE"; then
        fw_ok=1
    elif iptables -t nat -L POSTROUTING -n -v 2>/dev/null | grep -q "MASQUERADE.*${TUN_IF}"; then
        fw_ok=1
    fi

    printf '{"route_enable":"%s","advertise_routes":"%s","accept_routes":"%s","extra_routes":"%s","lan_masquerade":"%s","applied_extra_routes":"%s","prefs_advertise_routes":"%s","prefs_route_all":%s,"firewall_masquerade":%s,"lan_if":"%s","active_routes":"%s"}' \
        "$(json_escape "$rt_en")" \
        "$(json_escape "$adv_cfg")" \
        "$(json_escape "$acc_cfg")" \
        "$(json_escape "$ext_cfg")" \
        "$(json_escape "$masq_cfg")" \
        "$(json_escape "$applied_ext")" \
        "$(json_escape "$prefs_adv")" \
        "$prefs_route_all" \
        "$fw_ok" \
        "$(json_escape "$lan_if")" \
        "$(json_escape "$active_routes")"
}

do_apply() {
    silent=${1:-0}
    ts_en=$(dbus get tailscale_enable)
    if [ "$ts_en" != "1" ]; then
        clear_extra_routes
        clear_firewall_rules
        [ "$silent" = "1" ] && exit 0
        reply error "请先打开 Tailscale 插件总开关。"
    fi

    rt_en=$(dbus get tailscale_route_enable)
    [ "$rt_en" = "1" ] || rt_en=0
    adv_raw=$(dbus get tailscale_advertise_routes)
    acc_en=$(dbus get tailscale_accept_routes)
    [ "$acc_en" = "1" ] || acc_en=0
    ext_raw=$(dbus get tailscale_extra_routes)
    masq_en=$(dbus get tailscale_lan_masquerade)
    [ "$masq_en" = "0" ] || masq_en=1

    adv_csv=""
    ext_csv=""
    if [ "$rt_en" = "1" ]; then
        if ! normalize_cidr_list "$adv_raw" 1 "宣告本地子网"; then
            reply error "$NORM_ERR"
        fi
        adv_csv=$NORM_OUT
        if ! normalize_cidr_list "$ext_raw" 0 "手动静态路由"; then
            reply error "$NORM_ERR"
        fi
        ext_csv=$NORM_OUT
        dbus set tailscale_advertise_routes="$adv_csv"
        dbus set tailscale_extra_routes="$ext_csv"
    fi

    if [ "$silent" = "1" ]; then
        wait_for_socket || exit 0
    fi
    sock=$(find_socket) || reply error "未找到 tailscaled 本地接口，请检查运行日志并重启插件。"

    if [ "$rt_en" = "1" ]; then
        adv_json=$(csv_to_json_array "$adv_csv")
        route_all_bool=false
        [ "$acc_en" = "1" ] && route_all_bool=true
        patch_body="{\"AdvertiseRoutes\":${adv_json},\"AdvertiseRoutesSet\":true,\"RouteAll\":${route_all_bool},\"RouteAllSet\":true}"
        res=$(local_request "$sock" -X PATCH -H 'Content-Type: application/json' \
            -d "$patch_body" 'http://local-tailscaled.sock/localapi/v0/prefs' 2>&1) || \
            reply error "应用 Tailscale 路由配置失败：${res}"
        apply_firewall_rules
        if [ -n "$ext_csv" ]; then
            apply_extra_routes "$ext_csv"
            ext_rc=$?
            if [ "$ext_rc" -eq 1 ]; then
                [ "$silent" = "1" ] && exit 0
                reply error "Tailscale 路由已保存，但未检测到 ${TUN_IF} 网卡，请先完成账号登录并重启插件。"
            elif [ "$ext_rc" -ne 0 ]; then
                [ "$silent" = "1" ] && exit 0
                reply error "手动静态路由写入失败：${ROUTE_ERR}"
            fi
        else
            clear_extra_routes
        fi
    else
        patch_body='{"AdvertiseRoutes":[],"AdvertiseRoutesSet":true,"RouteAll":false,"RouteAllSet":true}'
        res=$(local_request "$sock" -X PATCH -H 'Content-Type: application/json' \
            -d "$patch_body" 'http://local-tailscaled.sock/localapi/v0/prefs' 2>&1) || \
            reply error "关闭 Tailscale 路由配置失败：${res}"
        clear_extra_routes
        clear_firewall_rules
    fi

    [ "$silent" = "1" ] && exit 0
    reply ok "$(build_status_json "$sock")"
}

case "$ACTION" in
    status)
        if [ "$(dbus get tailscale_enable)" != "1" ]; then
            reply ok "$(build_status_json "")"
        fi
        sock=$(find_socket 2>/dev/null || true)
        reply ok "$(build_status_json "$sock")"
        ;;
    apply)
        do_apply 0
        ;;
    apply_silent)
        do_apply 1
        ;;
    apply_firewall)
        apply_firewall_rules
        if [ "$(dbus get tailscale_enable)" = "1" ] && [ "$(dbus get tailscale_route_enable)" = "1" ]; then
            ext_raw=$(dbus get tailscale_extra_routes)
            if normalize_cidr_list "$ext_raw" 0 "手动静态路由"; then
                [ -n "$NORM_OUT" ] && apply_extra_routes "$NORM_OUT" >/dev/null 2>&1 || true
            fi
        fi
        exit 0
        ;;
    clear)
        clear_extra_routes
        clear_firewall_rules
        exit 0
        ;;
    *)
        reply error "不支持的子网路由操作：${ACTION}"
        ;;
esac
