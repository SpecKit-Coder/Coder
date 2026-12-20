#!/bin/sh
set -eu

# CAP_NET_ADMIN is capability 12.
has_net_admin() {
    cap="$(awk '/^CapEff:/ { print $2 }' /proc/self/status)"
    [ $(( 0x$cap >> 12 & 1 )) = 1 ]
}

# lo is let through whole because Docker's DNS at 127.0.0.11 is DNATed to a port it picks.
lock_egress() { # iptables-command ip-family reject-with
    "$1" -P OUTPUT DROP
    "$1" -F OUTPUT
    "$1" -A OUTPUT -o lo -j ACCEPT
    "$1" -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    for net in $(ip -o "$2" addr show | awk '$2 != "lo" { print $2 "," $4 }'); do
        "$1" -A OUTPUT -o "${net%%,*}" -d "${net#*,}" -j ACCEPT
    done
    "$1" -A OUTPUT -j REJECT --reject-with "$3"
}

if has_net_admin; then
    lock_egress iptables -4 icmp-admin-prohibited
    # A kernel booted with ipv6.disable=1 has no ip6tables tables, and no IPv6 to lock.
    if [ -e /proc/net/if_inet6 ]; then lock_egress ip6tables -6 icmp6-adm-prohibited; fi
else
    echo "[router] WARNING: no NET_ADMIN, so outbound traffic is not locked; PermitOpen *:22 is the only limit" >&2
fi

mkdir -p -m 0700 /coder/ssh /etc/ssh/keys
if [ ! -f /coder/ssh/ssh_host_ed25519_key ]; then
    ssh-keygen -q -t ed25519 -N '' -C coder-router -f /coder/ssh/ssh_host_ed25519_key
fi
# A Windows bind mount shows the key as 0777, and sshd refuses a key that open.
install -m 0600 /coder/ssh/ssh_host_ed25519_key /etc/ssh/keys/ssh_host_ed25519_key

if [ -z "${CODER_AUTHORIZED_KEYS:-}" ]; then
    echo "[router] WARNING: CODER_AUTHORIZED_KEYS is empty, so the jump host accepts no key" >&2
fi
install -d -m 0755 /home/jump/.ssh
printf '%s\n' "${CODER_AUTHORIZED_KEYS:-}" > /home/jump/.ssh/authorized_keys
chmod 0644 /home/jump/.ssh/authorized_keys

case "${1:-}" in
    nginx)
        /usr/sbin/sshd -t
        /usr/sbin/sshd -D -e &
        ;;
esac
exec "$@"
