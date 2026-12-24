#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

readonly NFT_TABLE="wifi_bridge"
readonly INSTALLED_BIN="/usr/local/sbin/wifi-bridge"
readonly NM_DISPATCHER_DIR="/etc/NetworkManager/dispatcher.d"
readonly NM_DISPATCHER_FILE="${NM_DISPATCHER_DIR}/99-zz-kalighost-wifi-bridge"
readonly LEGACY_NM_DISPATCHER_FILE="${NM_DISPATCHER_DIR}/99-zz-dockerhack-wifi-bridge"
readonly LEGACY_QEMU_DISPATCHER="${NM_DISPATCHER_DIR}/99-qemu-wifi-bridge"

# Load non-sensitive defaults from ~/.config/kalighost/env without overriding CLI env vars
_load_kalighost_env() {
    local cfg="${KALIGHOST_CONFIG_FILE:-}"
    if [[ -z "$cfg" ]]; then
        if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
            local sudo_home
            sudo_home="$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6 || true)"
            if [[ -n "$sudo_home" ]]; then
                cfg="${sudo_home}/.config/kalighost/env"
            fi
        fi
        if [[ -z "$cfg" && -n "${HOME:-}" ]]; then
            cfg="${HOME}/.config/kalighost/env"
        fi
    fi
    [[ -n "$cfg" && -r "$cfg" ]] || return 0

    local line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        val="${val#\"}"
        val="${val%\"}"
        val="${val#\'}"
        val="${val%\'}"
        case "$key" in
            PARENT_IFACE) if [[ -z "${PARENT_IFACE:-}" ]]; then PARENT_IFACE="$val"; fi ;;
        esac
    done < "$cfg"
}

_load_kalighost_env

usage() {
    cat <<'EOF'
Usage: wifi-bridge.sh <command> [args]

Manage Layer-2 MAC-NAT in nftables (table netdev wifi_bridge) so Docker macvlan
containers and QEMU/KVM macvtap VMs work over 802.11 Wi-Fi interfaces with
dynamic DHCP from the LAN router.

Commands:
  setup [iface] [--dry-run] [--yes] [--force] [--bounce-vms] [--renew-containers[=always|if-needed]]
      Idempotently create or update table netdev wifi_bridge on <iface>
      (defaults to PARENT_IFACE or the active IPv4 default-route interface).
      Reuses a matching table without rebuilding, syncs active guest MACs,
      prunes stale MACs (only when Docker is reachable), and prompts [y/N]
      before rebuilding on mismatch unless --yes or --force is passed.
      --renew-containers=if-needed renews container DHCP only when the
      container lacks a valid IPv4 lease in <iface>'s current subnet.

  add-mac <mac>
      Register a guest MAC address in vm_macs and dhcp_chaddr_to_mac.

  del-mac <mac>
      Remove a guest MAC address from vm_macs and dhcp_chaddr_to_mac without
      deleting the shared table.

  prune-macs [iface] [--dry-run]
      Remove stale MACs from vm_macs and dhcp_chaddr_to_mac that do not belong
      to any currently running Docker macvlan container or running QEMU/libvirt VM.

  renew-containers [iface]
      Flush eth0 and trigger DHCP renewal inside all running Docker macvlan
      containers attached to <iface>.

  teardown [--force]
      Delete table netdev wifi_bridge. Refuses if vm_macs still has active MACs
      unless --force is specified.

  status
      Show the current netdev wifi_bridge table and registered MACs.

  is-wireless <iface>
      Exit 0 if <iface> is a wireless interface, 1 otherwise.

  install-nm-dispatcher [iface] [--dry-run] [--yes]
      Install a complementary NetworkManager dispatcher hook at
      /etc/NetworkManager/dispatcher.d/99-zz-kalighost-wifi-bridge that runs
      after bridgeqemu's 99-qemu-wifi-bridge without modifying it.
EOF
}

die() {
    printf '[ERROR] %s\n' "$*" >&2
    exit 1
}

warn() {
    printf '[WARN] %s\n' "$*" >&2
}

info() {
    printf '[INFO] %s\n' "$*"
}

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        die "This command requires root privileges (run with sudo)."
    fi
}

check_nft_version() {
    local ver_output major
    ver_output="$(nft --version 2>/dev/null || true)"
    major="$(printf '%s\n' "$ver_output" | sed -nE 's/.*v([0-9]+)\..*/\1/p' | head -n1)"
    if [[ -n "$major" && "$major" -lt 1 ]]; then
        die "nftables >= 1.0 is required (found: ${ver_output})."
    fi
}

preflight_deps() {
    local mode="$1"
    local verbose="${2:-0}"
    local -a req_cmds=()
    local -a opt_cmds=()
    local -a missing_req=()
    local -a missing_opt=()
    local cmd

    case "$mode" in
        setup)
            req_cmds=(nft ip awk grep sed tr sort)
            opt_cmds=(docker virsh)
            ;;
        mac)
            req_cmds=(nft grep tr)
            opt_cmds=()
            ;;
        prune)
            req_cmds=(nft ip awk grep tr sort)
            opt_cmds=(docker virsh)
            ;;
        renew)
            req_cmds=(docker ip awk)
            opt_cmds=()
            ;;
        teardown)
            req_cmds=(nft grep tr sort)
            opt_cmds=()
            ;;
        status)
            req_cmds=(nft)
            opt_cmds=()
            ;;
        dispatcher)
            req_cmds=(ip awk install mktemp readlink)
            opt_cmds=(nft restorecon virsh docker)
            ;;
        *)
            return 0
            ;;
    esac

    for cmd in "${req_cmds[@]}"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing_req+=("$cmd")
        fi
    done

    for cmd in "${opt_cmds[@]}"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing_opt+=("$cmd")
        fi
    done

    if [[ "${#missing_req[@]}" -gt 0 ]]; then
        printf '[ERROR] Missing required dependencies: %s\n' "${missing_req[*]}" >&2
        if [[ "${#missing_opt[@]}" -gt 0 ]]; then
            printf '[INFO] Missing optional dependencies: %s\n' "${missing_opt[*]}" >&2
        fi
        exit 1
    fi

    for cmd in "${req_cmds[@]}"; do
        if [[ "$cmd" == "nft" ]]; then
            check_nft_version
            break
        fi
    done

    if [[ "$verbose" -eq 1 ]]; then
        info "Preflight dependencies (required): OK (${req_cmds[*]})"
        if [[ "${#opt_cmds[@]}" -gt 0 ]]; then
            if [[ "${#missing_opt[@]}" -eq 0 ]]; then
                info "Preflight dependencies (optional): all available (${opt_cmds[*]})"
            else
                info "Preflight dependencies (optional missing): ${missing_opt[*]} (skipped gracefully)"
            fi
        fi
    elif [[ "${#missing_opt[@]}" -gt 0 ]]; then
        info "Optional tools not installed (skipped): ${missing_opt[*]}"
    fi
}

confirm_action() {
    local prompt="$1"
    local reply=""

    if [[ ! -t 0 ]]; then
        die "Confirmation required (${prompt}), but stdin is not interactive. Re-run with --yes."
    fi

    printf '[?] %s [y/N]: ' "$prompt"
    read -r reply || true
    case "${reply}" in
        y|Y|yes|YES)
            return 0
            ;;
        *)
            info "Aborted by user. No changes were applied."
            return 1
            ;;
    esac
}

detect_default_iface() {
    ip -4 route show default | awk '{print $5; exit}'
}

is_wireless_iface() {
    local iface="$1"
    [[ -n "$iface" ]] || return 1
    [[ "$iface" == wl* || -d "/sys/class/net/${iface}/wireless" ]]
}

normalize_mac() {
    local raw="$1"
    local lowered
    lowered="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')"
    if [[ ! "$lowered" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]]; then
        die "Invalid MAC address: ${raw}"
    fi
    printf '%s\n' "$lowered"
}

mac_to_hex() {
    local mac="$1"
    printf '0x%s\n' "${mac//:/}"
}

table_exists() {
    nft list table netdev "$NFT_TABLE" >/dev/null 2>&1
}

get_registered_macs() {
    {
        nft list set netdev "$NFT_TABLE" vm_macs 2>/dev/null || true
        nft list map netdev "$NFT_TABLE" dhcp_chaddr_to_mac 2>/dev/null || true
    } \
        | grep -oE '([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}' \
        | tr '[:upper:]' '[:lower:]' \
        | sort -u || true
}

docker_is_ready() {
    command -v docker >/dev/null 2>&1 || return 1
    docker info >/dev/null 2>&1
}

# Outputs "<container_id>\t<container_name>\t<mac>" for running Docker macvlan containers on <iface>.
get_docker_macvlan_containers() {
    local target_iface="$1"
    docker_is_ready || return 0

    local net_id net_name parent cid cname mac
    while IFS=$'\t' read -r net_id net_name; do
        [[ -z "$net_id" ]] && continue
        parent="$(docker network inspect -f '{{index .Options "parent"}}' "$net_id" 2>/dev/null || true)"
        [[ "$parent" == "$target_iface" ]] || continue

        while IFS= read -r cid; do
            [[ -z "$cid" ]] && continue
            cname="$(docker inspect -f '{{.Name}}' "$cid" 2>/dev/null | sed 's|^/||' || true)"
            mac="$(docker inspect -f "{{with index .NetworkSettings.Networks \"${net_name}\"}}{{.MacAddress}}{{end}}" "$cid" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
            # Under --ipam-driver=null, Docker may omit .MacAddress in inspect; read eth0 directly
            if [[ -z "$mac" ]]; then
                mac="$(docker exec "$cid" cat /sys/class/net/eth0/address 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
            fi
            if [[ -z "$mac" ]]; then
                mac="$(docker exec "$cid" sh -c "ip -o link show dev eth0 2>/dev/null | awk '{for(i=1;i<=NF;i++) if(\$i==\"link/ether\"){print \$(i+1); exit}}'" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
            fi
            if [[ -z "$mac" ]]; then
                warn "Could not determine eth0 MAC address for running container ${cname:-$cid}."
            fi
            printf '%s\t%s\t%s\n' "$cid" "${cname:-$cid}" "$mac"
        done < <(docker ps -q --filter "network=${net_id}" 2>/dev/null || true)
    done < <(docker network ls --filter driver=macvlan --format '{{.ID}}{{"\t"}}{{.Name}}' 2>/dev/null || true)
}

get_docker_macvlan_macs() {
    local target_iface="$1"
    get_docker_macvlan_containers "$target_iface" | awk -F'\t' '$3 != "" {print $3}'
}

# Outputs "<vm_name>\t<mac>" for running QEMU/libvirt VMs attached to <iface> via direct/macvtap.
# Uses virsh list --state-running + virsh domiflist (no python3 required).
get_libvirt_vm_interfaces() {
    local target_iface="${1:-}"
    command -v virsh >/dev/null 2>&1 || return 0

    local vm mac
    while IFS= read -r vm; do
        [[ -z "$vm" ]] && continue
        while IFS= read -r mac; do
            [[ -n "$mac" ]] && printf '%s\t%s\n' "$vm" "$mac"
        done < <(
            virsh --connect qemu:///system domiflist "$vm" 2>/dev/null \
                | awk -v dev="$target_iface" '
                    NR > 2 && $2 == "direct" && (dev == "" || $3 == dev) && $5 ~ /^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/ {
                        print tolower($5)
                    }
                ' || true
        )
    done < <(virsh --connect qemu:///system list --state-running --name 2>/dev/null || true)
}

get_active_guest_macs() {
    local target_iface="$1"
    {
        get_docker_macvlan_macs "$target_iface"
        get_libvirt_vm_interfaces "$target_iface" | awk -F'\t' '$2 != "" {print $2}'
    } | sort -u
}

sync_docker_macvlan_macs() {
    local target_iface="$1"
    table_exists || return 0

    if command -v docker >/dev/null 2>&1 && ! docker_is_ready; then
        warn "Docker daemon is not reachable; cannot sync Docker macvlan MACs."
        return 1
    fi

    local cid cname mac synced=0 rc=0
    while IFS=$'\t' read -r cid cname mac; do
        [[ -z "$cid" ]] && continue
        if [[ -z "$mac" ]]; then
            warn "Skipping MAC sync for container ${cname}: MAC address unavailable."
            rc=1
            continue
        fi
        if add_mac_elements "$mac"; then
            info "Ensured MAC ${mac} (${cname}) in netdev ${NFT_TABLE}."
            synced=$((synced + 1))
        else
            rc=1
        fi
    done < <(get_docker_macvlan_containers "$target_iface")

    if [[ "$synced" -eq 0 && "$rc" -eq 0 ]]; then
        info "No running Docker macvlan containers found on ${target_iface}."
    fi
    return "$rc"
}

sync_libvirt_vm_macs() {
    local target_iface="$1"
    table_exists || return 0

    local vm mac rc=0
    while IFS=$'\t' read -r vm mac; do
        [[ -z "$vm" || -z "$mac" ]] && continue
        if add_mac_elements "$mac"; then
            info "Ensured MAC ${mac} (VM ${vm}) in netdev ${NFT_TABLE}."
        else
            rc=1
        fi
    done < <(get_libvirt_vm_interfaces "$target_iface")
    return "$rc"
}

sync_active_guest_macs() {
    local target_iface="$1"
    local rc=0
    sync_docker_macvlan_macs "$target_iface" || rc=1
    sync_libvirt_vm_macs "$target_iface" || rc=1
    return "$rc"
}

prune_stale_macs() {
    local target_iface="$1"
    local dry_run="${2:-0}"

    if ! table_exists; then
        info "Table netdev ${NFT_TABLE} is not loaded; nothing to prune."
        return 0
    fi

    if command -v docker >/dev/null 2>&1 && ! docker_is_ready; then
        warn "Docker daemon is not reachable; skipping stale MAC pruning to preserve active container MACs."
        return 0
    fi

    local -a active_macs=()
    local -a registered_macs=()
    local -a stale_macs=()
    local mac active is_active

    while IFS= read -r mac; do
        [[ -n "$mac" ]] && active_macs+=("$mac")
    done < <(get_active_guest_macs "$target_iface")

    while IFS= read -r mac; do
        [[ -n "$mac" ]] && registered_macs+=("$mac")
    done < <(get_registered_macs)

    for mac in "${registered_macs[@]}"; do
        is_active=0
        for active in "${active_macs[@]}"; do
            if [[ "$mac" == "$active" ]]; then
                is_active=1
                break
            fi
        done
        if [[ "$is_active" -eq 0 ]]; then
            stale_macs+=("$mac")
        fi
    done

    if [[ "${#stale_macs[@]}" -eq 0 ]]; then
        info "No stale MACs found in netdev ${NFT_TABLE} (active: ${#active_macs[@]})."
        return 0
    fi

    if [[ "$dry_run" -eq 1 ]]; then
        info "[DRY-RUN] Would prune ${#stale_macs[@]} stale MAC(s) from netdev ${NFT_TABLE}: ${stale_macs[*]}"
        return 0
    fi

    for mac in "${stale_macs[@]}"; do
        del_mac_elements "$mac"
        printf '[-] Pruned stale MAC %s from netdev %s.\n' "$mac" "$NFT_TABLE"
    done
}

get_iface_ipv4_subnets() {
    local target_iface="$1"
    ip -4 -o route show dev "$target_iface" scope link 2>/dev/null \
        | awk '$1 ~ /^[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+\/[0-9]+$/ {print $1}' \
        | grep -Ev '^(169\.254\.|198\.18\.250\.)' \
        | sort -u || true
}

renew_container_dhcp() {
    local cid="$1"
    local cname="${2:-$cid}"
    local mode="${3:-always}"
    local target_iface="${4:-}"
    local host_subnets=""
    local out=""
    local rc=0

    if [[ "$mode" == "if-needed" && -n "$target_iface" ]]; then
        host_subnets="$(get_iface_ipv4_subnets "$target_iface" | tr '\n' ' ')"
    fi

    # shellcheck disable=SC2016
    out="$(docker exec -u root "$cid" sh -c '
        set -eu
        mode="$1"
        host_subnets="$2"
        lockfile="/run/kalighost-dhcp.lock"

        has_valid_subnet_ip() {
            cur_ip="$(ip -4 -o addr show dev eth0 scope global 2>/dev/null \
                | awk "{print \$4}" \
                | grep -Ev "^(169\.254\.|198\.18\.250\.)" \
                | head -n1 || true)"
            [ -n "$cur_ip" ] || return 1
            [ -n "$host_subnets" ] || return 1
            cur_subnets="$(ip -4 -o route show dev eth0 scope link 2>/dev/null \
                | awk "\$1 ~ /^[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+\/[0-9]+$/ {print \$1}" \
                | grep -Ev "^(169\.254\.|198\.18\.250\.)" \
                | sort -u || true)"
            [ -n "$cur_subnets" ] || return 1
            for cs in $cur_subnets; do
                for hs in $host_subnets; do
                    if [ "$cs" = "$hs" ]; then
                        return 0
                    fi
                done
            done
            return 1
        }

        if command -v flock >/dev/null 2>&1; then
            exec 9>"$lockfile"
            if ! flock -w 20 9; then
                echo "Timed out waiting for ${lockfile}" >&2
                exit 1
            fi
        fi

        if [ "$mode" = "if-needed" ] && has_valid_subnet_ip; then
            echo "SKIPPED_VALID_LEASE"
            exit 0
        fi

        ip link set dev eth0 up
        ip -4 addr flush dev eth0 2>/dev/null || true
        ip -4 route del default dev eth0 2>/dev/null || true
        if command -v dhcpcd >/dev/null 2>&1; then
            dhcpcd -4 -x eth0 >/dev/null 2>&1 || true
            rm -f /var/lib/dhcpcd/*eth0*.lease /var/db/dhcpcd/*eth0*.lease 2>/dev/null || true
            if ip link show dev tun0 >/dev/null 2>&1; then
                dhcpcd -4 -1 -L -t 15 -C hostname -C resolv.conf -G eth0
            else
                dhcpcd -4 -1 -L -t 15 -C hostname eth0
            fi
        elif command -v dhclient >/dev/null 2>&1; then
            dhclient -4 -r eth0 >/dev/null 2>&1 || true
            dhclient -4 -1 eth0 9>&-
        elif command -v udhcpc >/dev/null 2>&1; then
            udhcpc -i eth0 -n -q -t 8 -T 2
        else
            echo "No DHCP client found inside container (expected dhcpcd, dhclient, or udhcpc)" >&2
            exit 1
        fi
    ' _ "$mode" "$host_subnets" 2>&1)" || rc=$?

    if [[ "$rc" -eq 0 ]]; then
        local new_ip
        new_ip="$(docker exec "$cid" sh -c "ip -4 -o addr show dev eth0 scope global | awk '{print \$4}' | grep -Ev '^(169\.254\.|198\.18\.250\.)' | head -n1" 2>/dev/null || true)"
        if [[ "$out" == *"SKIPPED_VALID_LEASE"* ]]; then
            info "Container ${cname} already has valid IPv4 lease (${new_ip:-unknown}) in ${target_iface}'s subnet; skipping DHCP flush."
        else
            info "Renewed DHCP lease for container ${cname}: ${new_ip:-acquired}"
        fi
    else
        warn "Failed to renew DHCP lease inside container ${cname} (rc=${rc}): ${out:-no output}"
        return 1
    fi
}

renew_docker_macvlan_containers() {
    local target_iface="$1"
    local mode="${2:-always}"

    if command -v docker >/dev/null 2>&1 && ! docker_is_ready; then
        warn "Docker daemon is not reachable; skipping container DHCP renewal."
        return 1
    fi

    local cid cname mac rc=0
    while IFS=$'\t' read -r cid cname mac; do
        [[ -z "$cid" ]] && continue
        if [[ -n "$mac" ]] && table_exists; then
            add_mac_elements "$mac" || rc=1
        fi
        renew_container_dhcp "$cid" "$cname" "$mode" "$target_iface" || rc=1
    done < <(get_docker_macvlan_containers "$target_iface")
    return "$rc"
}

add_mac_elements() {
    local mac="$1"
    local mac_hex err rc=0
    mac_hex="$(mac_to_hex "$mac")"
    if ! err="$(nft add element netdev "$NFT_TABLE" vm_macs "{ ${mac} }" 2>&1)"; then
        warn "Failed to add MAC ${mac} to netdev ${NFT_TABLE} vm_macs: ${err}"
        rc=1
    fi
    if ! err="$(nft add element netdev "$NFT_TABLE" dhcp_chaddr_to_mac "{ ${mac_hex} : ${mac} }" 2>&1)"; then
        warn "Failed to add MAC ${mac} (${mac_hex}) to netdev ${NFT_TABLE} dhcp_chaddr_to_mac: ${err}"
        rc=1
    fi
    return "$rc"
}

del_mac_elements() {
    local mac="$1"
    local mac_hex
    mac_hex="$(mac_to_hex "$mac")"
    nft delete element netdev "$NFT_TABLE" vm_macs "{ ${mac} }" 2>/dev/null || true
    nft delete element netdev "$NFT_TABLE" dhcp_chaddr_to_mac "{ ${mac_hex} : ${mac} }" 2>/dev/null || true
}

table_matches_state() {
    local iface="$1"
    local mac_host="$2"
    local ip_host="$3"
    local dump iface_re ip_re

    dump="$(nft list table netdev "$NFT_TABLE" 2>/dev/null)" || return 1

    iface_re="$(printf '%s' "$iface" | sed 's/[.[\*^$+?(){}|/]/\\&/g')"
    ip_re="${ip_host//./\\.}"

    grep -Eq "device \"?${iface_re}\"?([[:space:]]|;|$)" <<< "$dump" || return 1
    grep -Fq "set vm_macs" <<< "$dump" || return 1
    grep -Fq "map dhcp_chaddr_to_mac" <<< "$dump" || return 1
    grep -Fq "map ip_to_mac" <<< "$dump" || return 1
    grep -Eq "ether saddr set ${mac_host}([[:space:]]|;|$)" <<< "$dump" || return 1
    grep -Eq "arp daddr ip != ${ip_re}([[:space:]]|;|$)" <<< "$dump" || return 1
    grep -Eq "ip daddr != ${ip_re}([[:space:]]|;|$)" <<< "$dump" || return 1
    return 0
}

extract_table_field() {
    local dump="$1"
    local field="$2"
    case "$field" in
        iface)
            printf '%s\n' "$dump" | sed -nE 's/.*hook egress device "?([^"[:space:];]+)"?.*/\1/p' | head -n1
            ;;
        mac)
            printf '%s\n' "$dump" | sed -nE 's/.*ether saddr set (([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}).*/\1/p' | head -n1
            ;;
        ip)
            printf '%s\n' "$dump" | sed -nE 's/.*arp daddr ip != ([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+).*/\1/p' | head -n1
            ;;
    esac
}

cmd_setup() {
    local iface=""
    local force=0
    local assume_yes=0
    local dry_run=0
    local bounce_vms=0
    local renew_mode="none"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --force)
                force=1
                shift
                ;;
            --yes|-y)
                assume_yes=1
                shift
                ;;
            --dry-run)
                dry_run=1
                shift
                ;;
            --bounce-vms)
                bounce_vms=1
                shift
                ;;
            --renew-containers|--renew-containers=always)
                renew_mode="always"
                shift
                ;;
            --renew-containers=if-needed)
                renew_mode="if-needed"
                shift
                ;;
            --renew-containers=*)
                die "Invalid value for --renew-containers: ${1#--renew-containers=} (expected 'always' or 'if-needed')."
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            -*)
                die "Unknown option for setup: $1"
                ;;
            *)
                if [[ -z "$iface" ]]; then
                    iface="$1"
                    shift
                else
                    die "Unexpected argument for setup: $1"
                fi
                ;;
        esac
    done

    if [[ "$bounce_vms" -eq 1 && "$renew_mode" == "none" ]]; then
        renew_mode="always"
    fi

    preflight_deps setup "$dry_run"
    if [[ "$dry_run" -eq 0 ]]; then
        require_root
    fi

    if [[ -z "$iface" ]]; then
        iface="${PARENT_IFACE:-$(detect_default_iface)}"
    fi
    [[ -n "$iface" ]] || die "Could not detect an active default-route interface. Pass <iface> explicitly."

    if [[ ! -r "/sys/class/net/${iface}/address" ]]; then
        die "Interface '${iface}' does not exist or its MAC address is unreadable."
    fi

    local mac_host ip_host
    mac_host="$(tr '[:upper:]' '[:lower:]' < "/sys/class/net/${iface}/address")"
    ip_host="$(ip -4 -o addr show dev "$iface" scope global | awk '{print $4}' | cut -d/ -f1 | head -n1)"

    if [[ -z "$mac_host" || -z "$ip_host" ]]; then
        die "Interface '${iface}' does not have an active IPv4 address yet."
    fi

    local existing_table=0
    local existing_dump=""

    if [[ "${EUID}" -ne 0 ]]; then
        warn "Running --dry-run without root; cannot read live nftables table (run with sudo for live table diff)."
    elif existing_dump="$(nft list table netdev "$NFT_TABLE" 2>/dev/null)"; then
        existing_table=1
    fi

    if [[ "$existing_table" -eq 1 && "$force" -eq 0 ]] && table_matches_state "$iface" "$mac_host" "$ip_host"; then
        info "Reusing existing table netdev ${NFT_TABLE} on ${iface} (${ip_host} / ${mac_host}) without recreating it."
        if [[ "$dry_run" -eq 1 ]]; then
            local -a dry_macs=()
            local dmac
            while IFS= read -r dmac; do
                [[ -n "$dmac" ]] && dry_macs+=("$dmac")
            done < <(get_active_guest_macs "$iface")
            if [[ "${#dry_macs[@]}" -gt 0 ]]; then
                info "[DRY-RUN] Would ensure ${#dry_macs[@]} active guest MAC(s) in ${NFT_TABLE}: ${dry_macs[*]}"
            fi
            prune_stale_macs "$iface" 1
            if [[ "$renew_mode" != "none" ]]; then
                info "[DRY-RUN] Would trigger DHCP renewal (${renew_mode}) on active Docker macvlan containers attached to ${iface}."
            else
                info "[DRY-RUN] No table rebuild needed."
            fi
        else
            local sync_rc=0
            sync_active_guest_macs "$iface" || sync_rc=$?
            prune_stale_macs "$iface" 0
            if [[ "$renew_mode" != "none" ]]; then
                renew_docker_macvlan_containers "$iface" "$renew_mode" || sync_rc=1
            fi
            return "$sync_rc"
        fi
        return 0
    fi

    # Collect ONLY currently active guest MACs (stale MACs are dropped automatically on rebuild)
    local -a active_macs=()
    local -a active_containers=()
    local mac cid cname

    while IFS=$'\t' read -r cid cname _; do
        [[ -z "$cid" ]] && continue
        active_containers+=("${cname}")
    done < <(get_docker_macvlan_containers "$iface")

    while IFS= read -r mac; do
        if [[ "$mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]]; then
            active_macs+=("$mac")
        fi
    done < <(get_active_guest_macs "$iface")

    if [[ "$existing_table" -eq 1 ]]; then
        local cur_iface cur_mac cur_ip
        cur_iface="$(extract_table_field "$existing_dump" iface)"
        cur_mac="$(extract_table_field "$existing_dump" mac)"
        cur_ip="$(extract_table_field "$existing_dump" ip)"

        if [[ "${cur_ip:-}" != "$ip_host" || "${cur_iface:-}" != "$iface" ]]; then
            renew_mode="always"
        fi

        printf '\n[PLAN] Existing table netdev %s differs from target state:\n' "$NFT_TABLE"
        printf '  - Interface : %s -> %s\n' "${cur_iface:-unknown}" "$iface"
        printf '  - Host IP   : %s -> %s\n' "${cur_ip:-unknown}" "$ip_host"
        printf '  - Host MAC  : %s -> %s\n' "${cur_mac:-unknown}" "$mac_host"
        printf '  - Active guest MACs to keep: %d%s\n' \
            "${#active_macs[@]}" \
            "${active_macs[*]:+ (${active_macs[*]})}"
        if [[ "$renew_mode" != "none" && "${#active_containers[@]}" -gt 0 ]]; then
            printf '  - Docker macvlan DHCP renewal : %d container(s) (%s) [mode=%s]\n' \
                "${#active_containers[@]}" "${active_containers[*]}" "$renew_mode"
        fi
        if [[ "$bounce_vms" -eq 1 ]]; then
            printf '  - QEMU/libvirt VM links       : will be bounced after rebuild\n'
        fi

        if [[ "$dry_run" -eq 1 ]]; then
            info "[DRY-RUN] Would atomically rebuild table netdev ${NFT_TABLE} with ${#active_macs[@]} active MAC(s) (pruning stale ones). No changes applied."
            return 0
        fi

        if [[ "$assume_yes" -eq 0 && "$force" -eq 0 ]]; then
            confirm_action "Rebuild table netdev ${NFT_TABLE} with the changes above?" || return 1
        fi
    else
        if [[ "$dry_run" -eq 1 ]]; then
            printf '\n[PLAN] Would configure nftables table netdev %s:\n' "$NFT_TABLE"
            printf '  - Interface : %s\n' "$iface"
            printf '  - Host IP   : %s\n' "$ip_host"
            printf '  - Host MAC  : %s\n' "$mac_host"
            printf '  - Discovered active guest MACs: %d%s\n' \
                "${#active_macs[@]}" \
                "${active_macs[*]:+ (${active_macs[*]})}"
            if [[ "$renew_mode" != "none" && "${#active_containers[@]}" -gt 0 ]]; then
                printf '  - Docker macvlan DHCP renewal : %d container(s) (%s) [mode=%s]\n' \
                    "${#active_containers[@]}" "${active_containers[*]}" "$renew_mode"
            fi
            info "[DRY-RUN] No changes applied."
            return 0
        fi
    fi

    local vm_macs_elems="" dhcp_map_elems="" mac_hex mac_csv="" chaddr_csv=""
    if [[ "${#active_macs[@]}" -gt 0 ]]; then
        for mac in "${active_macs[@]}"; do
            mac_hex="$(mac_to_hex "$mac")"
            mac_csv+="${mac_csv:+, }${mac}"
            chaddr_csv+="${chaddr_csv:+, }${mac_hex} : ${mac}"
        done
        vm_macs_elems="        elements = { ${mac_csv} }"
        dhcp_map_elems="        elements = { ${chaddr_csv} }"
    fi

    nft -f - <<EOF
define MAC_HOST = ${mac_host}
define IP_HOST  = ${ip_host}

table netdev ${NFT_TABLE}
delete table netdev ${NFT_TABLE}

table netdev ${NFT_TABLE} {
    set vm_macs {
        type ether_addr
${vm_macs_elems}
    }

    map dhcp_chaddr_to_mac {
        typeof @th,288,48 : ether daddr
${dhcp_map_elems}
    }

    map ip_to_mac {
        type ipv4_addr : ether_addr
        flags dynamic, timeout
        timeout 1h
    }

    chain egress {
        type filter hook egress device "${iface}" priority 0; policy accept;

        # 1. Force BOOTP/DHCP Broadcast flag and zero IPv4 UDP checksum for guest DHCP requests
        ether saddr @vm_macs ether type ip udp sport 68 udp dport 67 counter @th,144,16 set 0x8000 udp checksum set 0

        # 2. Learn IPv4 -> guest MAC mapping from outbound IPv4 and ARP packets (excluding 0.0.0.0)
        ether saddr @vm_macs ether type ip ip saddr != 0.0.0.0 update @ip_to_mac { ip saddr : ether saddr }
        ether saddr @vm_macs ether type arp arp saddr ip != 0.0.0.0 update @ip_to_mac { arp saddr ip : ether saddr }

        # 3. Rewrite ARP sender MAC and Ethernet source MAC to host Wi-Fi MAC
        ether saddr @vm_macs ether type arp counter arp saddr ether set \$MAC_HOST
        ether saddr @vm_macs counter ether saddr set \$MAC_HOST
    }

    chain ingress {
        type filter hook ingress device "${iface}" priority 0; policy accept;

        # 1. Guest DHCP replies matched by BOOTP/DHCP chaddr (@th,288,48)
        ether type ip udp sport 67 udp dport 68 counter ether daddr set @th,288,48 map @dhcp_chaddr_to_mac accept
        ether type ip udp sport 67 udp dport 68 counter accept

        # 2. ARP replies for any guest IP (excluding host IP)
        arp operation reply arp daddr ip != \$IP_HOST counter ether daddr set arp daddr ip map @ip_to_mac arp daddr ether set arp daddr ip map @ip_to_mac accept

        # 3. Unicast IPv4 traffic to guests (excluding host IP and broadcast)
        ether type ip ether daddr \$MAC_HOST ip daddr != \$IP_HOST ip daddr != 255.255.255.255 counter ether daddr set ip daddr map @ip_to_mac
    }
}
EOF

    if [[ "$bounce_vms" -eq 1 ]]; then
        local vm vm_mac
        while IFS=$'\t' read -r vm vm_mac; do
            [[ -z "$vm" || -z "$vm_mac" ]] && continue
            if virsh --connect qemu:///system domif-setlink "$vm" "$vm_mac" down >/dev/null 2>&1; then
                sleep 1
                virsh --connect qemu:///system domif-setlink "$vm" "$vm_mac" up >/dev/null 2>&1 || true
            fi
        done < <(get_libvirt_vm_interfaces "$iface")
    fi

    local post_rc=0
    if [[ "$renew_mode" != "none" ]]; then
        renew_docker_macvlan_containers "$iface" "$renew_mode" || post_rc=1
    fi

    printf '[+] Configured nftables table netdev %s on %s (%s / %s) with %d active MAC(s).\n' \
        "$NFT_TABLE" "$iface" "$ip_host" "$mac_host" "${#active_macs[@]}"
    return "$post_rc"
}

cmd_prune_macs() {
    local iface=""
    local dry_run=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run)
                dry_run=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            -*)
                die "Unknown option for prune-macs: $1"
                ;;
            *)
                if [[ -z "$iface" ]]; then
                    iface="$1"
                    shift
                else
                    die "Unexpected argument for prune-macs: $1"
                fi
                ;;
        esac
    done

    preflight_deps prune "$dry_run"
    if [[ "$dry_run" -eq 0 ]]; then
        require_root
    elif [[ "${EUID}" -ne 0 ]]; then
        warn "Running prune-macs --dry-run without root; cannot read live nftables table (run with sudo)."
        return 0
    fi

    if [[ -z "$iface" ]]; then
        iface="${PARENT_IFACE:-$(detect_default_iface)}"
    fi
    [[ -n "$iface" ]] || die "Could not detect target interface. Pass <iface> explicitly."

    prune_stale_macs "$iface" "$dry_run"
}

cmd_renew_containers() {
    preflight_deps renew 0
    local iface="${1:-${PARENT_IFACE:-$(detect_default_iface)}}"
    [[ -n "$iface" ]] || die "Could not detect target interface. Pass <iface> explicitly."
    renew_docker_macvlan_containers "$iface"
}

cmd_add_mac() {
    preflight_deps mac 0
    require_root
    [[ $# -eq 1 ]] || die "Usage: wifi-bridge.sh add-mac <mac>"

    local mac
    mac="$(normalize_mac "$1")"

    if ! table_exists; then
        die "Table netdev ${NFT_TABLE} is not loaded. Run 'wifi-bridge.sh setup <iface>' first."
    fi

    add_mac_elements "$mac"
    printf '[+] Registered MAC %s in netdev %s.\n' "$mac" "$NFT_TABLE"
}

cmd_del_mac() {
    preflight_deps mac 0
    require_root
    [[ $# -eq 1 ]] || die "Usage: wifi-bridge.sh del-mac <mac>"

    local mac
    mac="$(normalize_mac "$1")"

    if ! table_exists; then
        info "Table netdev ${NFT_TABLE} is not loaded; nothing to remove for ${mac}."
        return 0
    fi

    del_mac_elements "$mac"
    printf '[-] Removed MAC %s from netdev %s.\n' "$mac" "$NFT_TABLE"
}

cmd_teardown() {
    preflight_deps teardown 0
    require_root

    local force=0
    if [[ "${1:-}" == "--force" ]]; then
        force=1
    elif [[ $# -gt 0 ]]; then
        die "Unknown argument for teardown: $1"
    fi

    if ! table_exists; then
        info "Table netdev ${NFT_TABLE} is not present."
        return 0
    fi

    local active_macs
    active_macs="$(get_registered_macs)"
    if [[ -n "$active_macs" && "$force" -eq 0 ]]; then
        warn "Table netdev ${NFT_TABLE} still has active MAC entries (other containers or QEMU VMs may be running):"
        printf '%s\n' "$active_macs" >&2
        die "Refusing to delete shared table. Remove those MACs first or pass --force."
    fi

    nft delete table netdev "$NFT_TABLE"
    printf '[-] Deleted nftables table netdev %s.\n' "$NFT_TABLE"
}

cmd_status() {
    preflight_deps status 0
    if ! table_exists; then
        info "Table netdev ${NFT_TABLE} is not loaded."
        return 1
    fi
    nft list table netdev "$NFT_TABLE"
}

cmd_install_nm_dispatcher() {
    local target_iface=""
    local assume_yes=0
    local dry_run=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --yes|-y)
                assume_yes=1
                shift
                ;;
            --dry-run)
                dry_run=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            -*)
                die "Unknown option for install-nm-dispatcher: $1"
                ;;
            *)
                if [[ -z "$target_iface" ]]; then
                    target_iface="$1"
                    shift
                else
                    die "Unexpected argument for install-nm-dispatcher: $1"
                fi
                ;;
        esac
    done

    preflight_deps dispatcher "$dry_run"
    if [[ "$dry_run" -eq 0 ]]; then
        require_root
    fi

    if [[ ! -d "$NM_DISPATCHER_DIR" ]]; then
        if [[ "$dry_run" -eq 1 ]]; then
            warn "NetworkManager dispatcher directory not found (${NM_DISPATCHER_DIR}). Installation would fail unless NetworkManager is installed."
        else
            die "NetworkManager dispatcher directory not found (${NM_DISPATCHER_DIR}). Is NetworkManager installed?"
        fi
    fi

    if [[ -z "$target_iface" ]]; then
        target_iface="${PARENT_IFACE:-$(detect_default_iface)}"
    fi
    [[ -n "$target_iface" ]] || die "Could not determine target interface. Pass <iface> explicitly."

    local script_path
    script_path="$(readlink -f "${BASH_SOURCE[0]}")"

    local bin_action="create"
    if [[ "$script_path" == "$INSTALLED_BIN" ]]; then
        bin_action="keep existing (already running from target path)"
    elif [[ -e "$INSTALLED_BIN" ]]; then
        bin_action="overwrite existing"
    fi

    local disp_action="create"
    if [[ -e "$NM_DISPATCHER_FILE" ]]; then
        disp_action="overwrite existing"
    fi

    local selinux_action="skip (restorecon not found)"
    if command -v restorecon >/dev/null 2>&1; then
        selinux_action="run restorecon -F on installed files"
    fi

    if [[ -f "$LEGACY_QEMU_DISPATCHER" ]]; then
        info "Detected existing bridgeqemu dispatcher: ${LEGACY_QEMU_DISPATCHER} (will NOT be modified)."
        info "${NM_DISPATCHER_FILE} is ordered lexicographically AFTER ${LEGACY_QEMU_DISPATCHER}:"
        info "  1) 99-qemu-wifi-bridge rebuilds table netdev ${NFT_TABLE} and syncs QEMU VMs."
        info "  2) 99-zz-kalighost-wifi-bridge reuses the table (no rebuild), syncs/prunes MACs, and renews container DHCP."
    fi

    if [[ -f "$LEGACY_NM_DISPATCHER_FILE" ]]; then
        info "Legacy dispatcher ${LEGACY_NM_DISPATCHER_FILE} detected (will be removed after installing ${NM_DISPATCHER_FILE})."
    fi

    printf '\n[PLAN] NetworkManager dispatcher installation:\n'
    printf '  - Target interface : %s\n' "$target_iface"
    printf '  - Helper binary    : %s (%s)\n' "$INSTALLED_BIN" "$bin_action"
    printf '  - Dispatcher hook  : %s (%s)\n' "$NM_DISPATCHER_FILE" "$disp_action"
    printf '  - Execution order  : runs AFTER 99-qemu-wifi-bridge (coexists without modifying it)\n'
    printf '  - Roaming behavior : ensures table netdev %s, re-injects active Docker MACs, prunes stale MACs, and renews container DHCP\n' "$NFT_TABLE"
    printf '  - Existing bridgeqemu hook : %s\n' "$([[ -f "$LEGACY_QEMU_DISPATCHER" ]] && printf 'FOUND (%s — untouched)' "$LEGACY_QEMU_DISPATCHER" || printf 'not found')"
    printf '  - SELinux labeling : %s\n' "$selinux_action"

    if [[ "$dry_run" -eq 1 ]]; then
        info "[DRY-RUN] No files were written or modified."
        return 0
    fi

    if [[ "$assume_yes" -eq 0 ]]; then
        confirm_action "Write ${INSTALLED_BIN} and ${NM_DISPATCHER_FILE}?" || return 1
    fi

    if [[ "$script_path" != "$INSTALLED_BIN" ]]; then
        install -o root -g root -m 0755 "$script_path" "$INSTALLED_BIN"
    fi

    local tmp_file
    tmp_file="$(mktemp)"
    cat > "$tmp_file" <<EOF
#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export HOME="\${HOME:-/root}"

IFACE="\${1:-}"
ACTION="\${2:-}"
TARGET_IFACE="${target_iface}"
BRIDGE_SCRIPT="${INSTALLED_BIN}"
QEMU_DISPATCHER="${LEGACY_QEMU_DISPATCHER}"

log_nm() {
    local level="\$1"
    shift
    if command -v logger >/dev/null 2>&1; then
        logger -t kalighost-wifi-bridge -p "user.\${level}" -- "\$*" || true
    else
        printf '[kalighost-wifi-bridge][%s] %s\n' "\$level" "\$*" >&2
    fi
}

if [[ "\$IFACE" != "\$TARGET_IFACE" ]]; then
    exit 0
fi

if [[ ! -x "\$BRIDGE_SCRIPT" ]]; then
    log_nm err "Bridge script not executable: \${BRIDGE_SCRIPT} (action=\${ACTION}, iface=\${IFACE})"
    exit 1
fi

run_bridge() {
    local out="" rc=0
    out="\$("\$BRIDGE_SCRIPT" "\$@" 2>&1)" || rc=\$?
    if [[ "\$rc" -ne 0 ]]; then
        log_nm err "Command failed (rc=\${rc}, action=\${ACTION}, iface=\${IFACE}): \${BRIDGE_SCRIPT} \$* | \${out}"
        return "\$rc"
    fi
    if [[ -n "\$out" ]]; then
        log_nm info "action=\${ACTION} iface=\${IFACE}: \$(printf '%s' "\$out" | tr '\n' ' ' | sed 's/[[:space:]]\+/ /g')"
    fi
    return 0
}

case "\$ACTION" in
    up|dhcp4-change|reapply)
        ip_host="\$(ip -4 -o addr show dev "\$IFACE" scope global 2>/dev/null | awk '{print \$4}' | cut -d/ -f1 | head -n1 || true)"
        if [[ -z "\$ip_host" ]]; then
            log_nm info "action=\${ACTION} iface=\${IFACE}: no global IPv4 address yet; deferring until dhcp4-change."
            exit 0
        fi

        renew_flag="--renew-containers=always"
        if [[ "\$ACTION" == "dhcp4-change" ]]; then
            renew_flag="--renew-containers=if-needed"
        fi

        if [[ -x "\$QEMU_DISPATCHER" ]]; then
            # 99-qemu-wifi-bridge already rebuilt wifi_bridge and bounced QEMU VMs;
            # reuse the table, sync/prune MACs, and renew container DHCP as needed.
            run_bridge setup "\$IFACE" --yes "\$renew_flag"
        else
            run_bridge setup "\$IFACE" --yes --bounce-vms "\$renew_flag"
        fi
        ;;
    down)
        if [[ ! -x "\$QEMU_DISPATCHER" ]]; then
            run_bridge teardown --force
        fi
        ;;
    *)
        exit 0
        ;;
esac
EOF

    install -o root -g root -m 0755 "$tmp_file" "$NM_DISPATCHER_FILE"
    rm -f "$tmp_file"

    if command -v restorecon >/dev/null 2>&1; then
        restorecon -F "$INSTALLED_BIN" "$NM_DISPATCHER_FILE" >/dev/null 2>&1 || true
    fi

    if [[ -f "$LEGACY_NM_DISPATCHER_FILE" ]]; then
        rm -f "$LEGACY_NM_DISPATCHER_FILE"
        printf '[+] Removed legacy NetworkManager dispatcher at %s\n' "$LEGACY_NM_DISPATCHER_FILE"
    fi

    printf '[+] Installed helper binary at %s\n' "$INSTALLED_BIN"
    printf '[+] Installed NetworkManager dispatcher at %s (interface: %s).\n' \
        "$NM_DISPATCHER_FILE" "$target_iface"
}

main() {
    local subcmd="${1:-}"
    if [[ -z "$subcmd" || "$subcmd" == "-h" || "$subcmd" == "--help" ]]; then
        usage
        exit 0
    fi
    shift

    case "$subcmd" in
        setup)
            cmd_setup "$@"
            ;;
        add-mac)
            cmd_add_mac "$@"
            ;;
        del-mac)
            cmd_del_mac "$@"
            ;;
        prune-macs)
            cmd_prune_macs "$@"
            ;;
        renew-containers)
            cmd_renew_containers "$@"
            ;;
        teardown)
            cmd_teardown "$@"
            ;;
        status)
            cmd_status "$@"
            ;;
        is-wireless)
            [[ $# -eq 1 ]] || die "Usage: wifi-bridge.sh is-wireless <iface>"
            is_wireless_iface "$1"
            ;;
        install-nm-dispatcher)
            cmd_install_nm_dispatcher "$@"
            ;;
        *)
            die "Unknown command: ${subcmd}. Run 'wifi-bridge.sh --help' for usage."
            ;;
    esac
}

main "$@"
