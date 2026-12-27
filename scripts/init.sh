#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

_CLI_BASE_DISTRO="${BASE_DISTRO:-}"
_CLI_AUR_HELPER="${AUR_HELPER:-}"
_CLI_KALIGHOST_PROFILE="${KALIGHOST_PROFILE:-}"
_CLI_PENTEST_USER="${PENTEST_USER:-}"
_CLI_USER_SHELL="${USER_SHELL:-}"
_CLI_PENTEST_CONTAINER="${PENTEST_CONTAINER:-}"
_CLI_PENTEST_HOSTNAME="${PENTEST_HOSTNAME:-}"
_CLI_PENTEST_NETWORK="${PENTEST_NETWORK:-}"
_CLI_PENTEST_IMAGE="${PENTEST_IMAGE:-}"
_CLI_WORKSPACE_DIR="${WORKSPACE_DIR:-}"
_CLI_WORKSPACE_DIR_SET=0
[[ -n "${WORKSPACE_DIR+x}" ]] && _CLI_WORKSPACE_DIR_SET=1
_CLI_PARENT_IFACE="${PARENT_IFACE:-}"

_load_kalighost_env_file() {
    local cfg="$1"
    local global_only="${2:-0}"
    [[ -r "$cfg" ]] || return 0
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
            PENTEST_NETWORK)   if [[ -z "$_CLI_PENTEST_NETWORK" && -z "${PENTEST_NETWORK:-}" ]]; then PENTEST_NETWORK="$val"; fi ;;
            PARENT_IFACE)      if [[ -z "$_CLI_PARENT_IFACE" && -z "${PARENT_IFACE:-}" ]]; then PARENT_IFACE="$val"; fi ;;
            BASE_DISTRO)       if [[ "$global_only" -eq 0 && -z "$_CLI_BASE_DISTRO" && -z "${BASE_DISTRO:-}" ]]; then BASE_DISTRO="$val"; fi ;;
            AUR_HELPER)        if [[ "$global_only" -eq 0 && -z "$_CLI_AUR_HELPER" && -z "${AUR_HELPER:-}" ]]; then AUR_HELPER="$val"; fi ;;
            PENTEST_USER)      if [[ "$global_only" -eq 0 && -z "$_CLI_PENTEST_USER" && -z "${PENTEST_USER:-}" ]]; then PENTEST_USER="$val"; fi ;;
            USER_SHELL)        if [[ "$global_only" -eq 0 && -z "$_CLI_USER_SHELL" && -z "${USER_SHELL:-}" ]]; then USER_SHELL="$val"; fi ;;
            PENTEST_CONTAINER) if [[ "$global_only" -eq 0 && -z "$_CLI_PENTEST_CONTAINER" && -z "${PENTEST_CONTAINER:-}" ]]; then PENTEST_CONTAINER="$val"; fi ;;
            PENTEST_HOSTNAME)  if [[ "$global_only" -eq 0 && -z "$_CLI_PENTEST_HOSTNAME" && -z "${PENTEST_HOSTNAME:-}" ]]; then PENTEST_HOSTNAME="$val"; fi ;;
            PENTEST_IMAGE)     if [[ "$global_only" -eq 0 && -z "$_CLI_PENTEST_IMAGE" && -z "${PENTEST_IMAGE:-}" ]]; then PENTEST_IMAGE="$val"; fi ;;
            WORKSPACE_DIR)     if [[ "$global_only" -eq 0 && "$_CLI_WORKSPACE_DIR_SET" -eq 0 && -z "${WORKSPACE_DIR+x}" ]]; then WORKSPACE_DIR="$val"; fi ;;
        esac
    done < "$cfg"
}

_load_kalighost_env() {
    local cfg_dir="${KALIGHOST_CONFIG_DIR:-${HOME}/.config/kalighost}"
    local global_cfg="${KALIGHOST_CONFIG_FILE:-${cfg_dir}/env}"
    local profile_cfg="${KALIGHOST_PROFILE_FILE:-}"
    local eff_distro="${_CLI_BASE_DISTRO:-${BASE_DISTRO:-}}"

    if [[ -z "$profile_cfg" ]]; then
        if [[ -n "${_CLI_KALIGHOST_PROFILE}" ]]; then
            profile_cfg="${cfg_dir}/profiles/${_CLI_KALIGHOST_PROFILE}.env"
        elif [[ "$eff_distro" == "arch" ]]; then
            profile_cfg="${cfg_dir}/profiles/ghostrider.env"
        elif [[ -r "${cfg_dir}/profiles/kalighost.env" ]]; then
            profile_cfg="${cfg_dir}/profiles/kalighost.env"
        fi
    fi

    if [[ -n "$profile_cfg" ]]; then
        _load_kalighost_env_file "$profile_cfg" 0
    fi

    # When targeting Arch explicitly without a legacy Arch flat file, only load global
    # network/interface keys from $global_cfg so legacy Kali flat keys cannot hijack ghostrider.
    if [[ "$eff_distro" == "arch" ]]; then
        _load_kalighost_env_file "$global_cfg" 1
    else
        _load_kalighost_env_file "$global_cfg" 0
    fi
}

_normalize_profile_defaults() {
    BASE_DISTRO="${BASE_DISTRO:-kali}"
    case "$BASE_DISTRO" in
        kali|arch) ;;
        *) die "Unsupported BASE_DISTRO '${BASE_DISTRO}' (expected: kali or arch)." ;;
    esac

    local default_name="kalighost"
    if [[ "$BASE_DISTRO" == "arch" ]]; then
        default_name="ghostrider"
        AUR_HELPER="${AUR_HELPER:-yay}"
        case "$AUR_HELPER" in
            yay|paru|none) ;;
            *) die "Unsupported AUR_HELPER '${AUR_HELPER}' (expected: yay, paru, or none)." ;;
        esac
        TARGET_DOCKERFILE="${REPO_DIR}/Dockerfile.arch"
    else
        AUR_HELPER="none"
        TARGET_DOCKERFILE="${REPO_DIR}/Dockerfile"
    fi

    PENTEST_IMAGE="${PENTEST_IMAGE:-${default_name}}"
    PENTEST_CONTAINER="${PENTEST_CONTAINER:-${default_name}}"
    PENTEST_NETWORK="${PENTEST_NETWORK:-kalighost-macvlan}"
    PENTEST_USER="${PENTEST_USER:-user}"
    USER_SHELL="${USER_SHELL:-${PENTEST_SHELL:-/bin/zsh}}"
    PENTEST_SHELL="${USER_SHELL}"
    PENTEST_HOSTNAME="${PENTEST_HOSTNAME:-${default_name}}"
    PENTEST_SHM_SIZE="${PENTEST_SHM_SIZE:-2g}"
    WORKSPACE_DIR="${WORKSPACE_DIR:-${PENTEST_WORKSPACE:-}}"
    PENTEST_WORKSPACE="${WORKSPACE_DIR}"
    PENTEST_ENABLE_USB="${PENTEST_ENABLE_USB:-0}"
    PENTEST_DNS="${PENTEST_DNS:-}"
    PARENT_IFACE="${PARENT_IFACE:-}"
}

MACVLAN_DUMMY_SUBNET="${MACVLAN_DUMMY_SUBNET:-198.18.250.0/24}"
MACVLAN_DUMMY_GATEWAY="${MACVLAN_DUMMY_GATEWAY:-198.18.250.1}"

FORCE_BUILD=0
RECREATE_NETWORK=0
RECREATE_CONTAINER=0
DRY_RUN=0
ASSUME_YES=0
IMAGE_MISMATCH_NOTE=""

usage() {
    cat <<'EOF'
Usage: scripts/init.sh [options]

Build the Kali (kalighost) or Arch Linux + BlackArch (ghostrider) image (if
needed), create a subnet-independent Docker macvlan network (--ipam-driver=null
with automatic dummy-subnet fallback) bound to the active parent interface, and
create the persistent container so it acquires a real dynamic IPv4 lease via
DHCP from the LAN router.

Options:
  --distro <kali|arch> Select base distribution (default: kali).
  --aur-helper <h>     AUR helper for Arch builds: yay, paru, or none (default: yay).
  --dry-run            Inspect host interface, dependencies, and existing Docker
                       resources, and print the planned actions without applying
                       any changes.
  --yes, -y            Skip interactive [y/N] confirmation before applying changes.
  --build              Force rebuilding the Docker image.
  --recreate-network   Recreate the macvlan network for the current interface
                       (or migrate from static IPAM to dynamic DHCP) and
                       reconnect all existing containers without deleting them.
  --recreate           Remove and recreate the container (and network if needed).
  -h, --help           Show this help message.

Environment overrides:
  BASE_DISTRO          Base distro: kali or arch (default: kali)
  AUR_HELPER           AUR helper for Arch: yay, paru, or none (default: yay)
  PARENT_IFACE         Parent network interface (default: active IPv4 default route)
  MACVLAN_DUMMY_SUBNET Non-routable fallback subnet if Docker rejects --ipam-driver=null
                       (default: 198.18.250.0/24; flushed before DHCP on startup)
  PENTEST_IMAGE        Docker image name (default: kalighost or ghostrider)
  PENTEST_CONTAINER    Container name (default: kalighost or ghostrider)
  PENTEST_NETWORK      Docker macvlan network name (default: kalighost-macvlan)
  PENTEST_USER         Container username (default: user)
  USER_SHELL           Container login shell (default: /bin/zsh)
  PENTEST_HOSTNAME     Container hostname (default: kalighost or ghostrider)
  WORKSPACE_DIR        Optional host directory mounted at /home/<user>/workspace
  PENTEST_ENABLE_USB   Set to 1 to pass /dev/bus/usb into the container (default: 0)
  PENTEST_DNS          Optional space-separated fallback DNS servers for the container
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

is_wireless_iface() {
    local iface="$1"
    [[ -n "$iface" ]] || return 1
    [[ "$iface" == wl* || -d "/sys/class/net/${iface}/wireless" ]]
}

get_selinux_mode() {
    if command -v getenforce >/dev/null 2>&1; then
        getenforce 2>/dev/null || printf 'Unknown\n'
    else
        printf 'Disabled\n'
    fi
}

selinux_is_active() {
    command -v getenforce >/dev/null 2>&1 || return 1
    local mode
    mode="$(getenforce 2>/dev/null || printf 'Disabled')"
    [[ -n "$mode" && "$mode" != "Disabled" ]]
}

detect_x11_display() {
    if [[ -n "${DISPLAY:-}" ]]; then
        printf '%s\n' "$DISPLAY"
        return 0
    fi

    [[ -d /tmp/.X11-unix ]] || return 1

    local my_uid best_owned="" best_owned_mtime=0 best_any="" best_any_mtime=0
    local sock name num owner mtime
    my_uid="$(id -u)"

    while IFS= read -r sock; do
        [[ -S "$sock" ]] || continue
        name="${sock##*/}"
        num="${name#X}"
        [[ "$num" =~ ^[0-9]+$ ]] || continue

        owner="$(stat -c '%u' "$sock" 2>/dev/null || printf '-1')"
        mtime="$(stat -c '%Y' "$sock" 2>/dev/null || printf '0')"

        if [[ "$owner" == "$my_uid" ]]; then
            if [[ -z "$best_owned" || "$mtime" -ge "$best_owned_mtime" ]]; then
                best_owned=":${num}"
                best_owned_mtime="$mtime"
            fi
        fi

        if [[ -z "$best_any" || "$mtime" -ge "$best_any_mtime" ]]; then
            best_any=":${num}"
            best_any_mtime="$mtime"
        fi
    done < <(find /tmp/.X11-unix -maxdepth 1 -type s -name 'X*' 2>/dev/null)

    if [[ -n "$best_owned" ]]; then
        printf '%s\n' "$best_owned"
        return 0
    fi
    if [[ -n "$best_any" ]]; then
        printf '%s\n' "$best_any"
        return 0
    fi
    return 1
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
            exit 0
            ;;
    esac
}

preflight_deps() {
    local -a req_cmds=(docker ip awk cut getent stat sort)
    local -a opt_cmds=(nft xhost python3 virsh)
    if selinux_is_active; then
        opt_cmds+=(restorecon)
    fi
    local -a missing_req=()
    local -a missing_opt=()
    local cmd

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

    info "Preflight dependencies (required): OK (${req_cmds[*]})"
    if [[ "${#missing_opt[@]}" -eq 0 ]]; then
        info "Preflight dependencies (optional): all available (${opt_cmds[*]})"
    else
        info "Preflight dependencies (optional missing): ${missing_opt[*]}"
    fi

    if ! docker info >/dev/null 2>&1; then
        die "Docker daemon is not reachable (ensure dockerd is running and your user has permission)."
    fi
}

detect_network_params() {
    if [[ -z "$PARENT_IFACE" ]]; then
        PARENT_IFACE="$(ip -4 route show default | awk '{print $5; exit}')"
    fi
    [[ -n "$PARENT_IFACE" ]] || die "Could not detect default IPv4 interface. Set PARENT_IFACE explicitly."

    ip link show dev "$PARENT_IFACE" >/dev/null 2>&1 || die "Interface '${PARENT_IFACE}' does not exist."

    HOST_IP="$(ip -4 -o addr show dev "$PARENT_IFACE" scope global | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)"

    if is_wireless_iface "$PARENT_IFACE" && ! command -v nft >/dev/null 2>&1; then
        warn "Parent interface '${PARENT_IFACE}' is wireless, but 'nft' (nftables >= 1.0) is not installed; Wi-Fi L2 MAC-NAT will be unavailable until nftables is installed."
    fi
}

find_conflicting_macvlan_networks() {
    local net_name parent ipam_driver subnet
    while IFS= read -r net_name; do
        [[ -z "$net_name" || "$net_name" == "$PENTEST_NETWORK" ]] && continue
        parent="$(docker network inspect -f '{{index .Options "parent"}}' "$net_name" 2>/dev/null || true)"
        if [[ "$parent" == "$PARENT_IFACE" ]]; then
            ipam_driver="$(docker network inspect -f '{{.IPAM.Driver}}' "$net_name" 2>/dev/null || true)"
            subnet="$(docker network inspect -f '{{if .IPAM.Config}}{{(index .IPAM.Config 0).Subnet}}{{end}}' "$net_name" 2>/dev/null || true)"
            printf '%s (parent=%s, ipam=%s%s)\n' \
                "$net_name" "$parent" "${ipam_driver:-default}" "${subnet:+, subnet=${subnet}}"
        fi
    done < <(docker network ls --filter driver=macvlan --format '{{.Name}}' 2>/dev/null || true)
}

inspect_and_plan() {
    PLAN_IMAGE_ACTION="reuse"
    PLAN_NET_ACTION="create"
    PLAN_CONTAINER_ACTION="create"
    PLAN_BLOCKER=""
    IMAGE_MISMATCH_NOTE=""

    EXISTING_NET_PARENT=""
    EXISTING_NET_IPAM=""
    EXISTING_NET_SUBNET=""
    CONFLICTING_MACVLANS=()

    if [[ "$FORCE_BUILD" -eq 1 ]] || ! docker image inspect "$PENTEST_IMAGE" >/dev/null 2>&1; then
        if docker image inspect "$PENTEST_IMAGE" >/dev/null 2>&1; then
            PLAN_IMAGE_ACTION="rebuild"
        else
            PLAN_IMAGE_ACTION="build"
        fi
    else
        local img_distro img_aur
        img_distro="$(docker image inspect -f '{{index .Config.Labels "org.kalighost.distro"}}' "$PENTEST_IMAGE" 2>/dev/null || true)"
        img_aur="$(docker image inspect -f '{{index .Config.Labels "org.kalighost.aur_helper"}}' "$PENTEST_IMAGE" 2>/dev/null || true)"
        [[ -z "$img_distro" ]] && img_distro="kali"
        [[ -z "$img_aur" ]] && img_aur="none"
        if [[ "$img_distro" != "$BASE_DISTRO" ]] || [[ "$BASE_DISTRO" == "arch" && "$img_aur" != "$AUR_HELPER" ]]; then
            PLAN_IMAGE_ACTION="rebuild"
            IMAGE_MISMATCH_NOTE="label mismatch: existing=${img_distro}/${img_aur}, desired=${BASE_DISTRO}/${AUR_HELPER}"
        fi
    fi

    local conflict
    while IFS= read -r conflict; do
        [[ -n "$conflict" ]] && CONFLICTING_MACVLANS+=("$conflict")
    done < <(find_conflicting_macvlan_networks)

    if docker network inspect "$PENTEST_NETWORK" >/dev/null 2>&1; then
        EXISTING_NET_PARENT="$(docker network inspect -f '{{index .Options "parent"}}' "$PENTEST_NETWORK" 2>/dev/null || true)"
        EXISTING_NET_IPAM="$(docker network inspect -f '{{.IPAM.Driver}}' "$PENTEST_NETWORK" 2>/dev/null || true)"
        EXISTING_NET_SUBNET="$(docker network inspect -f '{{if .IPAM.Config}}{{(index .IPAM.Config 0).Subnet}}{{end}}' "$PENTEST_NETWORK" 2>/dev/null || true)"

        local is_decoupled=0
        if [[ "$EXISTING_NET_IPAM" == "null" || "$EXISTING_NET_SUBNET" == "$MACVLAN_DUMMY_SUBNET" ]]; then
            is_decoupled=1
        fi

        if [[ "$RECREATE_NETWORK" -eq 0 && "$EXISTING_NET_PARENT" == "$PARENT_IFACE" && "$is_decoupled" -eq 1 ]]; then
            PLAN_NET_ACTION="reuse"
        elif [[ "$RECREATE_NETWORK" -eq 1 ]]; then
            PLAN_NET_ACTION="recreate"
        else
            PLAN_NET_ACTION="conflict"
            if [[ "$EXISTING_NET_PARENT" != "$PARENT_IFACE" ]]; then
                PLAN_BLOCKER="Existing network ${PENTEST_NETWORK} uses parent=${EXISTING_NET_PARENT} (current: ${PARENT_IFACE}). Re-run with --recreate-network."
            else
                PLAN_BLOCKER="Existing network ${PENTEST_NETWORK} is bound to static IPAM subnet ${EXISTING_NET_SUBNET:-unknown} (ipam=${EXISTING_NET_IPAM:-default}). Re-run with --recreate-network to migrate it to decoupled dynamic DHCP."
            fi
        fi
    elif [[ "${#CONFLICTING_MACVLANS[@]}" -gt 0 ]]; then
        PLAN_NET_ACTION="conflict"
        PLAN_BLOCKER="Another Docker macvlan network already uses parent interface ${PARENT_IFACE}: ${CONFLICTING_MACVLANS[*]}. Remove or reuse it before creating ${PENTEST_NETWORK}."
    fi

    if docker container inspect "$PENTEST_CONTAINER" >/dev/null 2>&1; then
        if [[ "$RECREATE_CONTAINER" -eq 1 || -n "$IMAGE_MISMATCH_NOTE" ]]; then
            PLAN_CONTAINER_ACTION="recreate"
        else
            PLAN_CONTAINER_ACTION="reuse"
        fi
    fi

    DETECTED_DISPLAY=""
    if DETECTED_DISPLAY="$(detect_x11_display)"; then
        :
    else
        DETECTED_DISPLAY=""
    fi

    printf '\n[PLAN] KaliGhost initialization summary:\n'
    printf '  Base profile:\n'
    if [[ "$BASE_DISTRO" == "arch" ]]; then
        printf '    - Base distro      : Arch Linux + BlackArch (AUR helper: %s)\n' "$AUR_HELPER"
    else
        printf '    - Base distro      : Kali Linux (kali-rolling)\n'
    fi
    printf '    - Dockerfile       : %s\n' "$TARGET_DOCKERFILE"
    printf '  Host interface & IP addressing:\n'
    printf '    - Parent interface : %s (%s)\n' "$PARENT_IFACE" "$(is_wireless_iface "$PARENT_IFACE" && printf 'wireless -> uses nftables wifi_bridge' || printf 'wired')"
    printf '    - Current host IP  : %s\n' "${HOST_IP:-none}"
    printf '    - Container IPAM   : dynamic DHCP via LAN router (--ipam-driver=null; fallback dummy %s + eth0 flush)\n' "$MACVLAN_DUMMY_SUBNET"
    printf '    - LAN coupling     : none (Wi-Fi roaming renews DHCP without recreating network/container)\n'

    printf '  Existing resources & planned actions:\n'
    printf '    - Image (%s)     : %s%s\n' "$PENTEST_IMAGE" "$PLAN_IMAGE_ACTION" "${IMAGE_MISMATCH_NOTE:+ (${IMAGE_MISMATCH_NOTE})}"
    printf '    - Network (%s)   : %s' "$PENTEST_NETWORK" "$PLAN_NET_ACTION"
    if [[ -n "$EXISTING_NET_PARENT" ]]; then
        printf ' (existing parent=%s, ipam=%s%s)' \
            "$EXISTING_NET_PARENT" "${EXISTING_NET_IPAM:-default}" "${EXISTING_NET_SUBNET:+, subnet=${EXISTING_NET_SUBNET}}"
    fi
    printf '\n'
    if [[ "${#CONFLICTING_MACVLANS[@]}" -gt 0 ]]; then
        printf '    - Other macvlan(s) on %s: %s\n' "$PARENT_IFACE" "${CONFLICTING_MACVLANS[*]}"
    fi
    printf '    - Container (%s) : %s (hostname=%s, NET_ADMIN, NET_RAW, /dev/net/tun, DHCP client)\n' \
        "$PENTEST_CONTAINER" "$PLAN_CONTAINER_ACTION" "$PENTEST_HOSTNAME"
    if selinux_is_active; then
        printf '    - X11 / GUI access : --security-opt label=disable (SELinux: %s), -v /tmp/.X11-unix:/tmp/.X11-unix (no :z/:Z)\n' \
            "$(get_selinux_mode)"
    else
        printf '    - X11 / GUI access : -v /tmp/.X11-unix:/tmp/.X11-unix\n'
    fi
    if [[ -n "$DETECTED_DISPLAY" ]]; then
        printf '    - Detected DISPLAY : %s\n' "$DETECTED_DISPLAY"
    else
        warn "No active X11/XWayland graphical session detected in /tmp/.X11-unix (container will be created without default DISPLAY)."
    fi
    if [[ -d /dev/dri ]]; then
        printf '    - GPU acceleration : --device /dev/dri + host video/render GIDs\n'
    fi
    if [[ -n "$PENTEST_WORKSPACE" ]]; then
        printf '    - Workspace mount  : %s -> /home/%s/workspace\n' "$PENTEST_WORKSPACE" "$PENTEST_USER"
    else
        printf '    - Workspace mount  : disabled (ephemeral/isolated — nothing mounted from host)\n'
    fi
    if [[ "$PENTEST_ENABLE_USB" == "1" ]]; then
        printf '    - USB passthrough  : enabled (/dev/bus/usb mounted + cgroup rules 166/188/189)\n'
    else
        printf '    - Hot-plug USB/Ser : device-cgroup rules (c 188:* ttyUSB, c 166:* ttyACM, c 189:* USB)\n'
    fi
    if [[ -n "$PENTEST_DNS" ]]; then
        printf '    - Fallback DNS     : %s\n' "$PENTEST_DNS"
    fi
}

build_image_if_needed() {
    if [[ "$PLAN_IMAGE_ACTION" == "reuse" ]]; then
        info "Reusing existing Docker image ${PENTEST_IMAGE} (use --build to rebuild)."
        return 0
    fi

    [[ -f "$TARGET_DOCKERFILE" ]] || die "Dockerfile not found: ${TARGET_DOCKERFILE}"

    printf '[+] Building Docker image %s (%s via %s)...\n' \
        "$PENTEST_IMAGE" "$BASE_DISTRO" "$(basename "$TARGET_DOCKERFILE")"
    local -a build_args=(
        -f "$TARGET_DOCKERFILE"
        --build-arg "USERNAME=${PENTEST_USER}"
        --build-arg "USER_SHELL=${PENTEST_SHELL}"
        --build-arg "USER_UID=$(id -u)"
        --build-arg "USER_GID=$(id -g)"
    )

    if [[ "$BASE_DISTRO" == "arch" ]]; then
        build_args+=(--build-arg "AUR_HELPER=${AUR_HELPER}")
    fi

    docker build "${build_args[@]}" -t "$PENTEST_IMAGE" "$REPO_DIR"
}

create_macvlan_network() {
    printf '[+] Creating decoupled macvlan network %s (parent=%s, ipam=null)...\n' \
        "$PENTEST_NETWORK" "$PARENT_IFACE"

    if docker network create \
        -d macvlan \
        --ipam-driver=null \
        -o "parent=${PARENT_IFACE}" \
        -o macvlan_mode=bridge \
        "$PENTEST_NETWORK" >/dev/null 2>&1; then
        CREATED_IPAM_MODE="null (pure DHCP)"
        return 0
    fi

    warn "Docker rejected --ipam-driver=null; falling back to non-routable dummy subnet ${MACVLAN_DUMMY_SUBNET} (eth0 is flushed before DHCP)."
    docker network create \
        -d macvlan \
        --subnet="${MACVLAN_DUMMY_SUBNET}" \
        --gateway="${MACVLAN_DUMMY_GATEWAY}" \
        -o "parent=${PARENT_IFACE}" \
        -o macvlan_mode=bridge \
        "$PENTEST_NETWORK" >/dev/null
    CREATED_IPAM_MODE="dummy ${MACVLAN_DUMMY_SUBNET} + eth0 flush before DHCP"
}

ensure_network() {
    CREATED_IPAM_MODE="${EXISTING_NET_IPAM:-null}"

    if [[ "$PLAN_NET_ACTION" == "reuse" ]]; then
        info "Reusing existing decoupled macvlan network ${PENTEST_NETWORK} (parent=${EXISTING_NET_PARENT}, ipam=${EXISTING_NET_IPAM:-default})."
        return 0
    fi

    if [[ "$PLAN_NET_ACTION" == "recreate" ]]; then
        printf '[+] Recreating macvlan network %s...\n' "$PENTEST_NETWORK"
        local -a attached_containers=()
        local -a stopped_containers=()
        local cname
        while IFS= read -r cname; do
            [[ -n "$cname" ]] && attached_containers+=("$cname")
        done < <(docker ps -a --filter "network=${PENTEST_NETWORK}" --format '{{.Names}}' 2>/dev/null || true)

        for cname in "${attached_containers[@]}"; do
            if [[ "$(docker inspect -f '{{.State.Running}}' "$cname" 2>/dev/null || printf 'false')" == "true" ]]; then
                stopped_containers+=("$cname")
                docker stop "$cname" >/dev/null
            fi
            docker network disconnect "$PENTEST_NETWORK" "$cname" >/dev/null 2>&1 || true
        done

        docker network rm "$PENTEST_NETWORK" >/dev/null
        create_macvlan_network

        for cname in "${attached_containers[@]}"; do
            if [[ "$cname" == "$PENTEST_CONTAINER" && "$PLAN_CONTAINER_ACTION" == "recreate" ]]; then
                continue
            fi
            if docker container inspect "$cname" >/dev/null 2>&1; then
                docker network connect "$PENTEST_NETWORK" "$cname" >/dev/null
                printf '[+] Reconnected container %s to %s.\n' "$cname" "$PENTEST_NETWORK"
            fi
        done

        if (( ${#stopped_containers[@]} > 0 )); then
            info "Container(s) stopped during network update: ${stopped_containers[*]}; run 'pentest' to start them again."
        fi
        return 0
    fi

    create_macvlan_network
}

collect_dri_groups() {
    local -a gids=()
    local grp gid dev

    for grp in video render; do
        gid="$(getent group "$grp" 2>/dev/null | cut -d: -f3 || true)"
        [[ -n "$gid" ]] && gids+=("$gid")
    done

    for dev in /dev/dri/card* /dev/dri/renderD*; do
        [[ -e "$dev" ]] || continue
        gid="$(stat -c '%g' "$dev" 2>/dev/null || true)"
        [[ -n "$gid" ]] && gids+=("$gid")
    done

    if [[ "${#gids[@]}" -gt 0 ]]; then
        printf '%s\n' "${gids[@]}" | sort -u
    fi
}

ensure_container() {
    if [[ "$PLAN_CONTAINER_ACTION" == "reuse" ]]; then
        info "Reusing existing container ${PENTEST_CONTAINER} (use --recreate to replace it)."
        return 0
    fi

    if [[ "$PLAN_CONTAINER_ACTION" == "recreate" ]]; then
        printf '[+] Removing existing container %s...\n' "$PENTEST_CONTAINER"
        docker rm -f "$PENTEST_CONTAINER" >/dev/null
    fi

    local -a create_args=(
        create
        --name "$PENTEST_CONTAINER"
        --hostname "$PENTEST_HOSTNAME"
        --network "$PENTEST_NETWORK"
        --label "org.kalighost.managed=true"
        --label "org.kalighost.distro=${BASE_DISTRO}"
        --label "org.kalighost.profile=${KALIGHOST_PROFILE:-$PENTEST_CONTAINER}"
        --ulimit "nofile=1024:524288"
    )

    if selinux_is_active; then
        create_args+=(--security-opt label=disable)
    fi

    create_args+=(
        --cap-add=NET_ADMIN
        --cap-add=NET_RAW
        --device=/dev/net/tun
        --device-cgroup-rule='c 188:* rmw'
        --device-cgroup-rule='c 166:* rmw'
        --device-cgroup-rule='c 189:* rmw'
        --shm-size="$PENTEST_SHM_SIZE"
        -v /tmp/.X11-unix:/tmp/.X11-unix
    )

    if [[ -n "${DETECTED_DISPLAY:-}" ]]; then
        create_args+=(-e "DISPLAY=${DETECTED_DISPLAY}")
    fi

    if [[ -d /dev/dri ]]; then
        create_args+=(--device /dev/dri)
        local gid
        while IFS= read -r gid; do
            [[ -n "$gid" ]] && create_args+=(--group-add "$gid")
        done < <(collect_dri_groups)
    fi

    if [[ "$PENTEST_ENABLE_USB" == "1" ]]; then
        create_args+=(
            -v /dev/bus/usb:/dev/bus/usb
        )
    fi

    if [[ -n "$PENTEST_WORKSPACE" ]]; then
        mkdir -p "$PENTEST_WORKSPACE"
        create_args+=(-v "${PENTEST_WORKSPACE}:/home/${PENTEST_USER}/workspace")
    fi

    if [[ -n "$PENTEST_DNS" ]]; then
        local -a dns_entries=()
        local dns_entry
        read -r -a dns_entries <<< "$PENTEST_DNS"
        for dns_entry in "${dns_entries[@]}"; do
            [[ -n "$dns_entry" ]] && create_args+=(--dns "$dns_entry")
        done
    fi

    create_args+=("$PENTEST_IMAGE")

    printf '[+] Creating container %s (hostname=%s, network=%s)...\n' \
        "$PENTEST_CONTAINER" "$PENTEST_HOSTNAME" "$PENTEST_NETWORK"
    docker "${create_args[@]}" >/dev/null
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --distro)
                [[ $# -ge 2 ]] || die "--distro requires an argument (kali or arch)."
                BASE_DISTRO="$2"
                _CLI_BASE_DISTRO="$2"
                shift 2
                ;;
            --aur-helper)
                [[ $# -ge 2 ]] || die "--aur-helper requires an argument (yay, paru, or none)."
                AUR_HELPER="$2"
                _CLI_AUR_HELPER="$2"
                shift 2
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            --yes|-y)
                ASSUME_YES=1
                shift
                ;;
            --build)
                FORCE_BUILD=1
                shift
                ;;
            --recreate-network)
                RECREATE_NETWORK=1
                shift
                ;;
            --recreate)
                RECREATE_CONTAINER=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "Unknown option: $1 (use --help for usage)"
                ;;
        esac
    done
}

main() {
    parse_args "$@"
    _load_kalighost_env
    _normalize_profile_defaults
    preflight_deps
    detect_network_params
    inspect_and_plan

    if [[ -n "$PLAN_BLOCKER" ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            warn "$PLAN_BLOCKER"
            info "[DRY-RUN] No changes were applied."
            exit 1
        fi
        die "$PLAN_BLOCKER"
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        info "[DRY-RUN] No changes were applied."
        exit 0
    fi

    if [[ "$PLAN_IMAGE_ACTION" == "reuse" && "$PLAN_NET_ACTION" == "reuse" && "$PLAN_CONTAINER_ACTION" == "reuse" ]]; then
        info "All resources are already configured; nothing to change."
        exit 0
    fi

    if [[ "$ASSUME_YES" -eq 0 ]]; then
        confirm_action "Apply the initialization plan above?"
    fi

    build_image_if_needed
    ensure_network
    ensure_container

    printf '\n[+] Initialization complete.\n'
    printf '    Parent interface : %s\n' "$PARENT_IFACE"
    printf '    Macvlan network  : %s (mode=bridge, IPAM=%s)\n' "$PENTEST_NETWORK" "$CREATED_IPAM_MODE"
    printf '    Container        : %s (hostname: %s, dynamic DHCP on startup)\n' "$PENTEST_CONTAINER" "$PENTEST_HOSTNAME"
    printf '\nNext step:\n'
    printf '    source "%s/pentest.sh" && pentest\n' "$SCRIPT_DIR"
}

main "$@"
