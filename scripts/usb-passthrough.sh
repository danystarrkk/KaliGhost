#!/usr/bin/env bash
set -euo pipefail

# KaliGhost interactive host device passthrough helper.
# Detects and safely passes host secondary Wi-Fi (phyX), serial (Arduino/ESP32),
# Bluetooth, and USB devices into the running KaliGhost container without
# touching the host's parent network interface or block/disk devices.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_BIN_DIR="${KALIGHOST_BIN_DIR:-${HOME}/.local/bin}"
INSTALLED_CLI="${LOCAL_BIN_DIR}/kalighost"

# Capture caller overrides before loading ~/.config/kalighost/env
_CLI_PENTEST_USER="${PENTEST_USER:-}"
_CLI_PENTEST_CONTAINER="${PENTEST_CONTAINER:-}"
_CLI_PENTEST_NETWORK="${PENTEST_NETWORK:-}"
_CLI_PARENT_IFACE="${PARENT_IFACE:-}"

_load_kalighost_env_file() {
    local cfg="$1"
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
            PENTEST_USER)      if [[ -z "$_CLI_PENTEST_USER" && -z "${PENTEST_USER:-}" ]]; then PENTEST_USER="$val"; fi ;;
            PENTEST_CONTAINER) if [[ -z "$_CLI_PENTEST_CONTAINER" && -z "${PENTEST_CONTAINER:-}" ]]; then PENTEST_CONTAINER="$val"; fi ;;
            PENTEST_NETWORK)   if [[ -z "$_CLI_PENTEST_NETWORK" && -z "${PENTEST_NETWORK:-}" ]]; then PENTEST_NETWORK="$val"; fi ;;
            PARENT_IFACE)      if [[ -z "$_CLI_PARENT_IFACE" && -z "${PARENT_IFACE:-}" ]]; then PARENT_IFACE="$val"; fi ;;
        esac
    done < "$cfg"
}

_load_kalighost_env() {
    local cfg_dir="${KALIGHOST_CONFIG_DIR:-${HOME}/.config/kalighost}"
    if [[ -n "${KALIGHOST_PROFILE_FILE:-}" ]]; then
        _load_kalighost_env_file "${KALIGHOST_PROFILE_FILE}"
    fi
    _load_kalighost_env_file "${KALIGHOST_CONFIG_FILE:-${cfg_dir}/env}"
}

_load_kalighost_env

PENTEST_USER="${_CLI_PENTEST_USER:-${PENTEST_USER:-user}}"
PENTEST_CONTAINER="${_CLI_PENTEST_CONTAINER:-${PENTEST_CONTAINER:-kalighost}}"
PENTEST_NETWORK="${_CLI_PENTEST_NETWORK:-${PENTEST_NETWORK:-kalighost-macvlan}}"
PARENT_IFACE="${_CLI_PARENT_IFACE:-${PARENT_IFACE:-}}"
KALIGHOST_MANAGED_CONTAINERS="${KALIGHOST_MANAGED_CONTAINERS:-}"

readonly ATTACHED_STATE_FILE="/run/kalighost-usb-attached"
SIBLING_OWNED_DEVS=()
SIBLING_ATT_LABELS=()

# CLI flags
LIST_ONLY=0
DRY_RUN=0
DETACH_MODE=0
ASSUME_YES=0
NO_COLOR_FLAG=0

# Terminal state
_CURSOR_HIDDEN=0
_ORIG_STTY=""
MENU_SELECTED_IDX=0
MULTI_SELECTED_INDICES=()
MULTI_ACTION=""

# Discovery arrays (parallel indexed)
# Host attachable candidates
CAND_TYPE=()      # wifi | serial | usb
CAND_KEY=()       # phyX | /dev/ttyUSB0 | /dev/bus/usb/001/004
CAND_META=()      # extra metadata (iface|mac|driver or major:minor or bus:dev|vid:pid)
CAND_LABEL=()     # human-readable row

# Protected / excluded tracking
PROTECTED_IFACES=()
PROTECTED_PHYS=()
EXCLUDED_NOTES=()

# Container attached devices
ATT_TYPE=()       # wifi | serial | usb
ATT_KEY=()        # phyX | /dev/ttyUSB0 | /dev/bus/usb/001/004
ATT_LABEL=()

_restore_tty() {
    if [[ -n "${_ORIG_STTY:-}" ]]; then
        stty "$_ORIG_STTY" 2>/dev/null || stty sane 2>/dev/null || true
        _ORIG_STTY=""
    fi
    if [[ "${_CURSOR_HIDDEN:-0}" -eq 1 ]]; then
        tput cnorm 2>/dev/null || printf '\033[?25h' || true
        _CURSOR_HIDDEN=0
    fi
}

_handle_sigint() {
    _restore_tty
    printf '\n'
    printf '  [INFO] Cancelled by user.\n'
    exit 130
}

trap _restore_tty EXIT TERM
trap _handle_sigint INT

# ------------------------------------------------------------------------------
# Dark Matte Visual Identity (matches kalighost.sh)
# ------------------------------------------------------------------------------
init_colors() {
    if [[ "$NO_COLOR_FLAG" -eq 1 || -n "${NO_COLOR:-}" || ! -t 1 ]]; then
        C_RESET=""
        C_BOLD=""
        C_SLATE=""
        C_MUTED=""
        C_ACCENT=""
        C_GREEN=""
        C_YELLOW=""
        C_RED=""
        C_HILITE=""
        return 0
    fi

    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'

    if [[ "${COLORTERM:-}" == "truecolor" || "${COLORTERM:-}" == "24bit" ]]; then
        C_SLATE=$'\033[38;2;75;85;99m'
        C_MUTED=$'\033[38;2;148;163;184m'
        C_ACCENT=$'\033[38;2;95;168;211m'
        C_GREEN=$'\033[38;2;115;201;145m'
        C_YELLOW=$'\033[38;2;229;192;123m'
        C_RED=$'\033[38;2;224;108;117m'
        C_HILITE=$'\033[48;2;31;41;55m'
    elif [[ "${TERM:-}" == *256color* ]] || (( $(tput colors 2>/dev/null || echo 8) >= 256 )); then
        C_SLATE=$'\033[38;5;242m'
        C_MUTED=$'\033[38;5;248m'
        C_ACCENT=$'\033[38;5;74m'
        C_GREEN=$'\033[38;5;108m'
        C_YELLOW=$'\033[38;5;180m'
        C_RED=$'\033[38;5;167m'
        C_HILITE=$'\033[48;5;236m'
    else
        C_SLATE=$'\033[90m'
        C_MUTED=$'\033[2m'
        C_ACCENT=$'\033[36m'
        C_GREEN=$'\033[32m'
        C_YELLOW=$'\033[33m'
        C_RED=$'\033[31m'
        C_HILITE=$'\033[7m'
    fi
}

print_section() {
    local title="$1"
    printf '\n%s── %s%s %s──────────────────────────────────────────────%s\n' \
        "$C_SLATE" "${C_BOLD}${C_ACCENT}" "$title" "$C_SLATE" "$C_RESET"
}

tag_ok()   { printf '  %s[OK]%s   %s\n' "${C_BOLD}${C_GREEN}" "$C_RESET" "$*"; }
tag_info() { printf '  %s[INFO]%s %s\n' "${C_BOLD}${C_ACCENT}" "$C_RESET" "$*"; }
tag_warn() { printf '  %s[WARN]%s %s\n' "${C_BOLD}${C_YELLOW}" "$C_RESET" "$*"; }
tag_err()  { printf '  %s[ERR]%s  %s\n' "${C_BOLD}${C_RED}" "$C_RESET" "$*" >&2; }
tag_plan() { printf '  %s[PLAN]%s %s\n' "${C_BOLD}${C_ACCENT}" "$C_RESET" "$*"; }

table_row() {
    local label="$1"
    local value="$2"
    printf '  %s%-24s%s %s\n' "$C_MUTED" "$label" "$C_RESET" "$value"
}

die() {
    tag_err "$*"
    exit 1
}

run_root() {
    if [[ "${EUID}" -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

usage() {
    cat <<'EOF'
Usage: kalighost usb [options]
       pentest-usb [options]

Detect and interactively pass host hardware devices into the running KaliGhost
container (secondary Wi-Fi USB phyX, serial Arduino/ESP32 /dev/ttyUSB* &
/dev/ttyACM*, Bluetooth, and raw USB /dev/bus/usb/*/*), or detach them back.

The host's active/parent Wi-Fi interface (e.g. wlo1) and all host block/storage
devices are strictly excluded and can never be passed through.

Options:
  --list           Read-only scan of detected host devices, excluded protected
                   interfaces, and currently attached container devices.
  --dry-run        Preview detected devices and planned actions without applying
                   any changes or starting the container.
  --detach         Open the detach selector to return attached devices to host.
  --yes, -y        Skip interactive confirmation before applying a [PLAN].
  --no-color       Disable ANSI colors (also honored via NO_COLOR or non-TTY).
  -h, --help       Show this help message.

Interactive keys:
  ↑ / ↓ (or k/j)   Move selection cursor
  Space            Toggle device selection ([x] / [ ])
  a                Select / deselect all
  d                Switch to detach mode (when devices are attached)
  Enter            Review [PLAN] and confirm
  Esc / q / Ctrl+C Cancel without changes
EOF
}

# ------------------------------------------------------------------------------
# Pure-Bash Single-Select & Multi-Select Menus
# ------------------------------------------------------------------------------
select_single_menu() {
    local prompt="$1"
    local default_idx="$2"
    shift 2
    local -a options=("$@")
    local count="${#options[@]}"

    (( count > 0 )) || die "Internal error: select_single_menu called with 0 options."
    if (( default_idx < 0 || default_idx >= count )); then
        default_idx=0
    fi

    if [[ "$DRY_RUN" -eq 1 || "$ASSUME_YES" -eq 1 || ! -t 0 || ! -t 1 ]]; then
        MENU_SELECTED_IDX="$default_idx"
        return 0
    fi

    local selected="$default_idx"
    local i key seq

    printf '  %s%s%s %s(↑/↓ move · Enter select · Esc/q/Ctrl+C cancel)%s\n' \
        "${C_BOLD}${C_ACCENT}" "$prompt" "$C_RESET" "$C_SLATE" "$C_RESET"

    _ORIG_STTY="$(stty -g 2>/dev/null || true)"
    printf '\033[?25l'
    _CURSOR_HIDDEN=1

    _draw_single_rows() {
        for (( i = 0; i < count; i++ )); do
            if [[ "$i" -eq "$selected" ]]; then
                printf '\r\033[K  %s%s ❯ %s %s\n' \
                    "$C_HILITE" "${C_BOLD}${C_ACCENT}" "${options[$i]}" "$C_RESET"
            else
                printf '\r\033[K    %s %s%s\n' \
                    "$C_MUTED" "${options[$i]}" "$C_RESET"
            fi
        done
    }

    _draw_single_rows

    while true; do
        if ! IFS= read -rsn1 key; then
            _restore_tty
            printf '\n'
            return 1
        fi

        if [[ "$key" == $'\x03' ]]; then
            _restore_tty
            printf '\n'
            exit 130
        elif [[ "$key" == $'\x1b' ]]; then
            seq=""
            IFS= read -rsn2 -t 0.05 seq || true
            if [[ -z "$seq" ]]; then
                _restore_tty
                printf '\n'
                return 1
            fi
            case "$seq" in
                '[A'|'OA') selected=$(( (selected - 1 + count) % count )) ;;
                '[B'|'OB') selected=$(( (selected + 1) % count )) ;;
                *) continue ;;
            esac
        elif [[ "$key" == "" ]]; then
            _restore_tty
            MENU_SELECTED_IDX="$selected"
            return 0
        elif [[ "$key" == "k" || "$key" == "K" ]]; then
            selected=$(( (selected - 1 + count) % count ))
        elif [[ "$key" == "j" || "$key" == "J" ]]; then
            selected=$(( (selected + 1) % count ))
        elif [[ "$key" == "q" || "$key" == "Q" ]]; then
            _restore_tty
            printf '\n'
            return 1
        else
            continue
        fi

        printf '\033[%dA' "$count"
        _draw_single_rows
    done
}

confirm_menu() {
    local prompt="$1"
    local default_ans="${2:-N}"

    if [[ "$ASSUME_YES" -eq 1 ]]; then
        return 0
    fi

    local default_idx=1
    [[ "$default_ans" == "Y" ]] && default_idx=0

    if [[ ! -t 0 || ! -t 1 ]]; then
        [[ "$default_ans" == "Y" ]]
        return $?
    fi

    if ! select_single_menu "$prompt" "$default_idx" "Yes" "No"; then
        return 1
    fi
    [[ "$MENU_SELECTED_IDX" -eq 0 ]]
}

# Pure-Bash multi-select menu (↑/↓ move, Space toggle, a toggle-all, d detach, Enter confirm)
select_multi_menu() {
    local prompt="$1"
    local allow_detach_hotkey="$2"
    shift 2
    local -a options=("$@")
    local count="${#options[@]}"

    MULTI_SELECTED_INDICES=()
    MULTI_ACTION="confirm"

    (( count > 0 )) || return 1

    if [[ ! -t 0 || ! -t 1 ]]; then
        return 1
    fi

    local -a checked=()
    local i cursor=0 key seq all_on
    for (( i = 0; i < count; i++ )); do
        checked+=(0)
    done

    local hint="↑/↓ move · Space toggle · a all · Enter confirm · Esc/q cancel"
    if [[ "$allow_detach_hotkey" == "1" ]]; then
        hint="↑/↓ move · Space toggle · a all · d detach · Enter confirm · Esc/q cancel"
    fi

    printf '  %s%s%s %s(%s)%s\n' \
        "${C_BOLD}${C_ACCENT}" "$prompt" "$C_RESET" "$C_SLATE" "$hint" "$C_RESET"

    _ORIG_STTY="$(stty -g 2>/dev/null || true)"
    printf '\033[?25l'
    _CURSOR_HIDDEN=1

    _draw_multi_rows() {
        local mark
        for (( i = 0; i < count; i++ )); do
            if [[ "${checked[$i]}" -eq 1 ]]; then
                mark="[x]"
            else
                mark="[ ]"
            fi

            if [[ "$i" -eq "$cursor" ]]; then
                if [[ "${checked[$i]}" -eq 1 ]]; then
                    printf '\r\033[K  %s%s ❯ %s%s %s%s %s\n' \
                        "$C_HILITE" "${C_BOLD}${C_ACCENT}" "${C_GREEN}${mark}" "${C_BOLD}${C_ACCENT}" "${options[$i]}" "$C_RESET" ""
                else
                    printf '\r\033[K  %s%s ❯ %s %s %s\n' \
                        "$C_HILITE" "${C_BOLD}${C_ACCENT}" "$mark" "${options[$i]}" "$C_RESET"
                fi
            else
                if [[ "${checked[$i]}" -eq 1 ]]; then
                    printf '\r\033[K    %s%s%s %s%s\n' \
                        "${C_BOLD}${C_GREEN}" "$mark" "$C_RESET" "${options[$i]}" "$C_RESET"
                else
                    printf '\r\033[K    %s%s %s%s\n' \
                        "$C_MUTED" "$mark" "${options[$i]}" "$C_RESET"
                fi
            fi
        done
    }

    _draw_multi_rows

    while true; do
        if ! IFS= read -rsn1 key; then
            _restore_tty
            printf '\n'
            MULTI_ACTION="cancel"
            return 1
        fi

        if [[ "$key" == $'\x03' ]]; then
            _restore_tty
            printf '\n'
            exit 130
        elif [[ "$key" == $'\x1b' ]]; then
            seq=""
            IFS= read -rsn2 -t 0.05 seq || true
            if [[ -z "$seq" ]]; then
                _restore_tty
                printf '\n'
                MULTI_ACTION="cancel"
                return 1
            fi
            case "$seq" in
                '[A'|'OA') cursor=$(( (cursor - 1 + count) % count )) ;;
                '[B'|'OB') cursor=$(( (cursor + 1) % count )) ;;
                *) continue ;;
            esac
        elif [[ "$key" == " " ]]; then
            if [[ "${checked[$cursor]}" -eq 1 ]]; then
                checked[cursor]=0
            else
                checked[cursor]=1
            fi
        elif [[ "$key" == "a" || "$key" == "A" ]]; then
            all_on=1
            for (( i = 0; i < count; i++ )); do
                if [[ "${checked[$i]}" -eq 0 ]]; then
                    all_on=0
                    break
                fi
            done
            for (( i = 0; i < count; i++ )); do
                if [[ "$all_on" -eq 1 ]]; then
                    checked[i]=0
                else
                    checked[i]=1
                fi
            done
        elif [[ "$allow_detach_hotkey" == "1" && ( "$key" == "d" || "$key" == "D" ) ]]; then
            _restore_tty
            MULTI_ACTION="detach"
            return 0
        elif [[ "$key" == "" ]]; then
            _restore_tty
            for (( i = 0; i < count; i++ )); do
                if [[ "${checked[$i]}" -eq 1 ]]; then
                    MULTI_SELECTED_INDICES+=("$i")
                fi
            done
            MULTI_ACTION="confirm"
            return 0
        elif [[ "$key" == "k" || "$key" == "K" ]]; then
            cursor=$(( (cursor - 1 + count) % count ))
        elif [[ "$key" == "j" || "$key" == "J" ]]; then
            cursor=$(( (cursor + 1) % count ))
        elif [[ "$key" == "q" || "$key" == "Q" ]]; then
            _restore_tty
            printf '\n'
            MULTI_ACTION="cancel"
            return 1
        else
            continue
        fi

        printf '\033[%dA' "$count"
        _draw_multi_rows
    done
}

# ------------------------------------------------------------------------------
# Safety & Protection Discovery (Parent Wi-Fi & Host Disks)
# ------------------------------------------------------------------------------
_array_contains() {
    local needle="$1"
    shift
    local item
    for item in "$@"; do
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

resolve_phy_for_iface() {
    local iface="$1"
    local phy_link="/sys/class/net/${iface}/phy80211"
    [[ -e "$phy_link" ]] || return 1
    if [[ -r "${phy_link}/name" ]]; then
        cat "${phy_link}/name" 2>/dev/null
    else
        basename "$(readlink -f "$phy_link" 2>/dev/null || true)"
    fi
}

_sanitize_text() {
    local raw="$1"
    # Strip ANSI/control characters, newlines, and replace field delimiter '|'
    printf '%s' "$raw" | tr '\r\n\t' '   ' | tr '|' '/' | tr -cd '[:print:]' | sed 's/  */ /g; s/^ //; s/ $//'
}

_add_protected_iface() {
    local iface="$1"
    [[ -n "$iface" ]] || return 0
    if (( ${#PROTECTED_IFACES[@]} == 0 )) || ! _array_contains "$iface" "${PROTECTED_IFACES[@]}"; then
        PROTECTED_IFACES+=("$iface")
    fi
    local phy=""
    if phy="$(resolve_phy_for_iface "$iface")" && [[ -n "$phy" ]]; then
        if (( ${#PROTECTED_PHYS[@]} == 0 )) || ! _array_contains "$phy" "${PROTECTED_PHYS[@]}"; then
            PROTECTED_PHYS+=("$phy")
        fi
    fi
}

discover_protected_interfaces() {
    PROTECTED_IFACES=()
    PROTECTED_PHYS=()

    local net_parent="" iface nm_iface mnet disp_iface

    # 1. Explicit PARENT_IFACE and KaliGhost macvlan network parent
    _add_protected_iface "$PARENT_IFACE"
    if command -v docker >/dev/null 2>&1 && docker network inspect "$PENTEST_NETWORK" >/dev/null 2>&1; then
        net_parent="$(docker network inspect -f '{{index .Options "parent"}}' "$PENTEST_NETWORK" 2>/dev/null || true)"
        _add_protected_iface "$net_parent"
    fi

    # 2. Parent of any other existing Docker macvlan network
    if command -v docker >/dev/null 2>&1; then
        while IFS= read -r mnet; do
            [[ -n "$mnet" ]] || continue
            net_parent="$(docker network inspect -f '{{index .Options "parent"}}' "$mnet" 2>/dev/null || true)"
            _add_protected_iface "$net_parent"
        done < <(docker network ls --filter driver=macvlan --format '{{.Name}}' 2>/dev/null || true)
    fi

    # 3. ALL IPv4 and IPv6 default-route interfaces (handles VPN + lower-metric routes)
    while IFS= read -r iface; do
        _add_protected_iface "$iface"
    done < <(
        {
            ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev" && i<NF) print $(i+1)}'
            ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev" && i<NF) print $(i+1)}'
        } | sort -u
    )

    # 4. Read-only KaliGhost NM dispatcher target interface (if present)
    if [[ -r /etc/NetworkManager/dispatcher.d/99-zz-kalighost-wifi-bridge ]]; then
        disp_iface="$(sed -nE 's/^TARGET_IFACE="([^"]+)"$/\1/p' /etc/NetworkManager/dispatcher.d/99-zz-kalighost-wifi-bridge 2>/dev/null | head -n1 || true)"
        _add_protected_iface "$disp_iface"
    fi

    # 5. Active NetworkManager Wi-Fi uplink (if nmcli is available)
    if command -v nmcli >/dev/null 2>&1; then
        while IFS= read -r nm_iface; do
            _add_protected_iface "$nm_iface"
        done < <(nmcli -t -f DEVICE,TYPE,STATE device status 2>/dev/null | awk -F: '$2=="wifi" && $3=="connected" {print $1}')
    fi

    # 6. Fail-closed protection: always protect onboard wlo* interfaces, and if no
    #    protected uplink was discovered at all (e.g. Wi-Fi roaming/disconnected),
    #    protect all onboard PCI wireless interfaces so host Wi-Fi is never offered.
    local net_dir net_if phy_dir phy_name subsys
    for net_dir in /sys/class/net/wlo*; do
        [[ -d "$net_dir" ]] || continue
        net_if="$(basename "$net_dir")"
        _add_protected_iface "$net_if"
    done

    if (( ${#PROTECTED_IFACES[@]} == 0 )); then
        for phy_dir in /sys/class/ieee80211/phy*; do
            [[ -d "$phy_dir" ]] || continue
            phy_name="$(basename "$phy_dir")"
            subsys=""
            if [[ -L "${phy_dir}/device/subsystem" ]]; then
                subsys="$(basename "$(readlink -f "${phy_dir}/device/subsystem" 2>/dev/null || true)")"
            fi
            if [[ "$subsys" == "pci" || "$phy_name" == "phy0" ]]; then
                if (( ${#PROTECTED_PHYS[@]} == 0 )) || ! _array_contains "$phy_name" "${PROTECTED_PHYS[@]}"; then
                    PROTECTED_PHYS+=("$phy_name")
                fi
                for net_dir in /sys/class/net/*; do
                    [[ -e "${net_dir}/phy80211" ]] || continue
                    net_if="$(basename "$net_dir")"
                    if [[ "$(resolve_phy_for_iface "$net_if" || true)" == "$phy_name" ]]; then
                        _add_protected_iface "$net_if"
                    fi
                done
            fi
        done
    fi
}

is_protected_iface() {
    local iface="$1"
    (( ${#PROTECTED_IFACES[@]} > 0 )) && _array_contains "$iface" "${PROTECTED_IFACES[@]}"
}

is_protected_phy() {
    local phy="$1"
    (( ${#PROTECTED_PHYS[@]} > 0 )) && _array_contains "$phy" "${PROTECTED_PHYS[@]}"
}

# Check if a USB sysfs device backs any protected parent network interface
usb_backs_protected_iface() {
    local usb_sysfs="$1"
    [[ -n "$usb_sysfs" && -d "$usb_sysfs" ]] || return 1
    local usb_real pif pif_real
    usb_real="$(readlink -f "$usb_sysfs" 2>/dev/null || true)"
    [[ -n "$usb_real" ]] || return 1

    if (( ${#PROTECTED_IFACES[@]} > 0 )); then
        for pif in "${PROTECTED_IFACES[@]}"; do
            pif_real="$(readlink -f "/sys/class/net/${pif}/device" 2>/dev/null || true)"
            if [[ -n "$pif_real" && ( "$pif_real" == "$usb_real" || "$pif_real" == "${usb_real}/"* ) ]]; then
                return 0
            fi
        done
    fi
    return 1
}

# Strictly identify USB Mass Storage / block devices so host disks can never be passed
usb_is_storage_or_disk() {
    local usb_sysfs="$1"
    local udev_props="$2"

    # Check udev properties
    if printf '%s\n' "$udev_props" | grep -Eq '^(ID_TYPE=disk|ID_USB_INTERFACES=.*:08)'; then
        return 0
    fi

    [[ -n "$usb_sysfs" && -d "$usb_sysfs" ]] || return 1

    local dev_cls=""
    [[ -r "${usb_sysfs}/bDeviceClass" ]] && dev_cls="$(tr -d '[:space:]' < "${usb_sysfs}/bDeviceClass" 2>/dev/null || true)"
    [[ "$dev_cls" == "08" ]] && return 0

    local cls_file cls
    for cls_file in "${usb_sysfs}"/*/bInterfaceClass; do
        [[ -r "$cls_file" ]] || continue
        cls="$(tr -d '[:space:]' < "$cls_file" 2>/dev/null || true)"
        [[ "$cls" == "08" ]] && return 0
    done

    if [[ -n "$(find "$usb_sysfs" -maxdepth 6 -name 'block' -type d 2>/dev/null | head -n1)" ]]; then
        return 0
    fi

    return 1
}

usb_is_hub() {
    local usb_sysfs="$1"
    local vid="$2"

    [[ "$vid" == "1d6b" ]] && return 0
    [[ -n "$usb_sysfs" && -r "${usb_sysfs}/bDeviceClass" ]] || return 1
    local dev_cls
    dev_cls="$(tr -d '[:space:]' < "${usb_sysfs}/bDeviceClass" 2>/dev/null || true)"
    [[ "$dev_cls" == "09" ]]
}

usb_is_bluetooth() {
    local usb_sysfs="$1"
    local udev_props="$2"
    local desc="$3"

    if printf '%s\n' "$udev_props" | grep -Eq '^ID_USB_INTERFACES=.*:e00101:'; then
        return 0
    fi
    if [[ -n "$usb_sysfs" && -d "$usb_sysfs" ]]; then
        local ifdir cls sub proto
        for ifdir in "${usb_sysfs}"/*:*; do
            [[ -d "$ifdir" ]] || continue
            cls="$(tr -d '[:space:]' < "${ifdir}/bInterfaceClass" 2>/dev/null || true)"
            sub="$(tr -d '[:space:]' < "${ifdir}/bInterfaceSubClass" 2>/dev/null || true)"
            proto="$(tr -d '[:space:]' < "${ifdir}/bInterfaceProtocol" 2>/dev/null || true)"
            if [[ "$cls" == "e0" && "$sub" == "01" && "$proto" == "01" ]]; then
                return 0
            fi
        done
    fi
    if printf '%s' "$desc" | grep -iq 'bluetooth'; then
        return 0
    fi
    return 1
}

resolve_usb_sysfs_dir() {
    local dev_path="$1"
    local bus_num="$2"
    local dev_num="$3"

    if command -v udevadm >/dev/null 2>&1; then
        local upath
        upath="$(udevadm info --query=path --name="$dev_path" 2>/dev/null || true)"
        if [[ -n "$upath" && -d "/sys${upath}" ]]; then
            printf '/sys%s\n' "$upath"
            return 0
        fi
    fi

    local bus_int=$((10#$bus_num))
    local dev_int=$((10#$dev_num))
    local d b dv
    for d in /sys/bus/usb/devices/*; do
        [[ -r "${d}/busnum" && -r "${d}/devnum" ]] || continue
        b="$(cat "${d}/busnum" 2>/dev/null || true)"
        dv="$(cat "${d}/devnum" 2>/dev/null || true)"
        if [[ "$b" == "$bus_int" && "$dv" == "$dev_int" ]]; then
            printf '%s\n' "$d"
            return 0
        fi
    done
    return 1
}

# ------------------------------------------------------------------------------
# Cross-Container Ownership Discovery (prevent double-attach across siblings)
# ------------------------------------------------------------------------------
discover_sibling_owned_devices() {
    SIBLING_OWNED_DEVS=()
    SIBLING_ATT_LABELS=()

    command -v docker >/dev/null 2>&1 || return 0
    docker info >/dev/null 2>&1 || return 0

    local -a siblings=()
    local cname
    while IFS= read -r cname; do
        [[ -z "$cname" || "$cname" == "$PENTEST_CONTAINER" ]] && continue
        if [[ "$(docker inspect -f '{{.State.Running}}' "$cname" 2>/dev/null || true)" == "true" ]]; then
            siblings+=("$cname")
        fi
    done < <(
        {
            docker ps --filter "label=org.kalighost.managed=true" --format '{{.Names}}' 2>/dev/null || true
            docker ps --filter "network=${PENTEST_NETWORK}" --format '{{.Names}}' 2>/dev/null || true
            printf '%s\n' kalighost ghostrider
            if [[ -n "${KALIGHOST_MANAGED_CONTAINERS:-}" ]]; then
                printf '%s\n' "${KALIGHOST_MANAGED_CONTAINERS}" | tr ', ' '\n'
            fi
        } | sed '/^$/d' | sort -u
    )

    local sib line ifname phy_name stype spath smaj sdesc cdev
    for sib in "${siblings[@]}"; do
        local -a sib_seen_phys=()
        # shellcheck disable=SC2016
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            ifname="${line%% *}"
            phy_name="${line#* }"
            [[ -n "$phy_name" ]] || continue
            if (( ${#sib_seen_phys[@]} > 0 )) && _array_contains "$phy_name" "${sib_seen_phys[@]}"; then
                continue
            fi
            sib_seen_phys+=("$phy_name")
            SIBLING_ATT_LABELS+=("$(printf '[Wi-Fi]  %-14s (%s) owned by %s' "$ifname" "$phy_name" "$sib")")
        done < <(docker exec "$sib" sh -c '
            for d in /sys/class/net/*; do
                [ -e "$d/phy80211" ] || continue
                ifn="$(basename "$d")"
                phy="$(cat "$d/phy80211/name" 2>/dev/null || basename "$(readlink -f "$d/phy80211" 2>/dev/null)" 2>/dev/null || true)"
                [ -n "$phy" ] && printf "%s %s\n" "$ifn" "$phy"
            done
        ' 2>/dev/null || true)

        local -a sib_seen_devs=()
        while IFS='|' read -r stype spath smaj sdesc; do
            [[ -n "$stype" && -n "$spath" ]] || continue
            if docker exec "$sib" test -c "$spath" >/dev/null 2>&1; then
                sib_seen_devs+=("$spath")
                SIBLING_OWNED_DEVS+=("${spath}|${sib}")
                local badge="[USB]   "
                [[ "$stype" == "serial" ]] && badge="[Serial]"
                SIBLING_ATT_LABELS+=("$(printf '%s %-22s (%s) %s [owned by %s]' "$badge" "$spath" "${smaj:-char}" "${sdesc:-}" "$sib")")
            fi
        done < <(docker exec "$sib" cat "$ATTACHED_STATE_FILE" 2>/dev/null || true)

        # shellcheck disable=SC2016
        while IFS= read -r cdev; do
            [[ -n "$cdev" ]] || continue
            if (( ${#sib_seen_devs[@]} > 0 )) && _array_contains "$cdev" "${sib_seen_devs[@]}"; then
                continue
            fi
            sib_seen_devs+=("$cdev")
            SIBLING_OWNED_DEVS+=("${cdev}|${sib}")
            SIBLING_ATT_LABELS+=("$(printf '[Serial] %-22s [owned by %s]' "$cdev" "$sib")")
        done < <(docker exec "$sib" sh -c '
            for d in /dev/ttyUSB* /dev/ttyACM*; do
                [ -c "$d" ] && printf "%s\n" "$d"
            done
        ' 2>/dev/null || true)
    done
}

device_owner_in_sibling() {
    local target_path="$1"
    local entry p owner
    for entry in "${SIBLING_OWNED_DEVS[@]}"; do
        p="${entry%%|*}"
        owner="${entry#*|}"
        if [[ "$p" == "$target_path" ]]; then
            printf '%s\n' "$owner"
            return 0
        fi
    done
    return 1
}

# ------------------------------------------------------------------------------
# Host Device Discovery
# ------------------------------------------------------------------------------
discover_host_devices() {
    CAND_TYPE=()
    CAND_KEY=()
    CAND_META=()
    CAND_LABEL=()
    EXCLUDED_NOTES=()

    # 1. Secondary Wi-Fi PHYs (/sys/class/ieee80211/phy*)
    local phy_dir phy_name net_dir net_if if_phy ifaces driver mac desc udev_out
    local vendor_db model_db
    for phy_dir in /sys/class/ieee80211/phy*; do
        [[ -d "$phy_dir" ]] || continue
        phy_name="$(basename "$phy_dir")"

        ifaces=""
        local protected_hit=0
        if is_protected_phy "$phy_name"; then
            protected_hit=1
        fi

        for net_dir in /sys/class/net/*; do
            [[ -e "${net_dir}/phy80211" ]] || continue
            net_if="$(basename "$net_dir")"
            if_phy="$(resolve_phy_for_iface "$net_if" || true)"
            if [[ "$if_phy" == "$phy_name" ]]; then
                if is_protected_iface "$net_if"; then
                    protected_hit=1
                fi
                if [[ -z "$ifaces" ]]; then
                    ifaces="$net_if"
                else
                    ifaces="${ifaces},${net_if}"
                fi
            fi
        done

        if [[ "$protected_hit" -eq 1 ]]; then
            EXCLUDED_NOTES+=("Wi-Fi parent excluded: ${ifaces:-unknown} (${phy_name}) — protected host uplink")
            continue
        fi

        driver="unknown"
        if [[ -L "${phy_dir}/device/driver" ]]; then
            driver="$(basename "$(readlink -f "${phy_dir}/device/driver" 2>/dev/null || printf 'unknown')")"
        fi

        mac="unknown"
        local first_if="${ifaces%%,*}"
        if [[ -n "$first_if" && -r "/sys/class/net/${first_if}/address" ]]; then
            mac="$(tr '[:upper:]' '[:lower:]' < "/sys/class/net/${first_if}/address" 2>/dev/null || printf 'unknown')"
        elif [[ -r "${phy_dir}/macaddress" ]]; then
            mac="$(tr '[:upper:]' '[:lower:]' < "${phy_dir}/macaddress" 2>/dev/null || printf 'unknown')"
        fi

        desc=""
        if command -v udevadm >/dev/null 2>&1 && [[ -e "${phy_dir}/device" ]]; then
            udev_out="$(udevadm info --query=property --path="$(readlink -f "${phy_dir}/device" 2>/dev/null)" 2>/dev/null || true)"
            vendor_db="$(printf '%s\n' "$udev_out" | sed -n 's/^ID_VENDOR_FROM_DATABASE=//p' | head -n1)"
            model_db="$(printf '%s\n' "$udev_out" | sed -n 's/^ID_MODEL_FROM_DATABASE=//p' | head -n1)"
            [[ -z "$vendor_db" ]] && vendor_db="$(printf '%s\n' "$udev_out" | sed -n 's/^ID_VENDOR=//p' | head -n1 | tr '_' ' ')"
            [[ -z "$model_db" ]] && model_db="$(printf '%s\n' "$udev_out" | sed -n 's/^ID_MODEL=//p' | head -n1 | tr '_' ' ')"
            desc="$(_sanitize_text "${vendor_db}${vendor_db:+ }${model_db}")"
        fi

        local row
        row="$(printf '[Wi-Fi]  %-12s %-6s drv=%-12s mac=%-17s %s' \
            "${ifaces:-(no-iface)}" "$phy_name" "$driver" "$mac" "${desc:-secondary wireless}")"
        CAND_TYPE+=("wifi")
        CAND_KEY+=("$phy_name")
        CAND_META+=("${ifaces:-none}|${driver}|${mac}")
        CAND_LABEL+=("$row")
    done

    # 2. Serial ports / Programmable hardware (/dev/ttyUSB*, /dev/ttyACM*)
    local dev_path maj_hex min_hex maj_dec min_dec vid pid vendor model serial_short label_desc
    for dev_path in /dev/ttyUSB* /dev/ttyACM*; do
        [[ -c "$dev_path" ]] || continue
        [[ ! -b "$dev_path" ]] || continue

        maj_hex="$(stat -c '%t' "$dev_path" 2>/dev/null || true)"
        min_hex="$(stat -c '%T' "$dev_path" 2>/dev/null || true)"
        [[ -n "$maj_hex" && -n "$min_hex" ]] || continue
        maj_dec=$((16#$maj_hex))
        min_dec=$((16#$min_hex))

        # Only allow standard USB serial (188) and CDC ACM (166) character majors
        if [[ "$maj_dec" -ne 188 && "$maj_dec" -ne 166 ]]; then
            continue
        fi

        local sib_owner=""
        if sib_owner="$(device_owner_in_sibling "$dev_path")"; then
            EXCLUDED_NOTES+=("Serial device owned by sibling container '${sib_owner}': ${dev_path} — detach from ${sib_owner} first")
            continue
        fi

        vid=""
        pid=""
        vendor=""
        model=""
        serial_short=""
        if command -v udevadm >/dev/null 2>&1; then
            udev_out="$(udevadm info --query=property --name="$dev_path" 2>/dev/null || true)"
            vid="$(printf '%s\n' "$udev_out" | sed -n 's/^ID_VENDOR_ID=//p' | head -n1)"
            pid="$(printf '%s\n' "$udev_out" | sed -n 's/^ID_MODEL_ID=//p' | head -n1)"
            vendor="$(printf '%s\n' "$udev_out" | sed -n 's/^ID_VENDOR_FROM_DATABASE=//p' | head -n1)"
            [[ -z "$vendor" ]] && vendor="$(printf '%s\n' "$udev_out" | sed -n 's/^ID_VENDOR=//p' | head -n1 | tr '_' ' ')"
            model="$(printf '%s\n' "$udev_out" | sed -n 's/^ID_MODEL_FROM_DATABASE=//p' | head -n1)"
            [[ -z "$model" ]] && model="$(printf '%s\n' "$udev_out" | sed -n 's/^ID_MODEL=//p' | head -n1 | tr '_' ' ')"
            serial_short="$(printf '%s\n' "$udev_out" | sed -n 's/^ID_SERIAL_SHORT=//p' | head -n1)"
        fi

        local vidpid="----:----"
        [[ -n "$vid" && -n "$pid" ]] && vidpid="${vid}:${pid}"
        label_desc="$(_sanitize_text "${vendor}${vendor:+ }${model}")"
        [[ -z "$label_desc" ]] && label_desc="USB Serial Device"
        [[ -n "$serial_short" ]] && label_desc="${label_desc} (SN:$(_sanitize_text "$serial_short"))"

        local row
        row="$(printf '[Serial] %-14s %s  %s (%s:%s)' \
            "$dev_path" "$vidpid" "$label_desc" "$maj_dec" "$min_dec")"
        CAND_TYPE+=("serial")
        CAND_KEY+=("$dev_path")
        CAND_META+=("${maj_dec}:${min_dec}|${vidpid}|${label_desc}")
        CAND_LABEL+=("$row")
    done

    # 3. Bluetooth & USB devices (/dev/bus/usb/*/*)
    local bus_num dev_num sysfs_dir lsusb_line bt_tag
    for dev_path in /dev/bus/usb/*/*; do
        [[ -c "$dev_path" ]] || continue
        [[ ! -b "$dev_path" ]] || continue

        maj_hex="$(stat -c '%t' "$dev_path" 2>/dev/null || true)"
        min_hex="$(stat -c '%T' "$dev_path" 2>/dev/null || true)"
        [[ -n "$maj_hex" && -n "$min_hex" ]] || continue
        maj_dec=$((16#$maj_hex))
        min_dec=$((16#$min_hex))
        [[ "$maj_dec" -eq 189 ]] || continue

        dev_num="$(basename "$dev_path")"
        bus_num="$(basename "$(dirname "$dev_path")")"
        [[ "$bus_num" =~ ^[0-9]{3}$ && "$dev_num" =~ ^[0-9]{3}$ ]] || continue

        udev_out=""
        if command -v udevadm >/dev/null 2>&1; then
            udev_out="$(udevadm info --query=property --name="$dev_path" 2>/dev/null || true)"
        fi
        sysfs_dir="$(resolve_usb_sysfs_dir "$dev_path" "$bus_num" "$dev_num" || true)"

        vid=""
        pid=""
        desc=""
        if command -v lsusb >/dev/null 2>&1; then
            lsusb_line="$(lsusb -s "${bus_num}:${dev_num}" 2>/dev/null | head -n1 || true)"
            if [[ -n "$lsusb_line" ]]; then
                vidpid="$(printf '%s\n' "$lsusb_line" | sed -nE 's/.*ID ([0-9a-fA-F]{4}:[0-9a-fA-F]{4}).*/\1/p')"
                vid="${vidpid%%:*}"
                pid="${vidpid##*:}"
                desc="$(printf '%s\n' "$lsusb_line" | sed -nE 's/.*ID [0-9a-fA-F]{4}:[0-9a-fA-F]{4}[[:space:]]*//p')"
            fi
        fi

        if [[ -z "$vid" && -n "$sysfs_dir" ]]; then
            vid="$(cat "${sysfs_dir}/idVendor" 2>/dev/null || true)"
            pid="$(cat "${sysfs_dir}/idProduct" 2>/dev/null || true)"
        fi
        if [[ -z "$desc" && -n "$sysfs_dir" ]]; then
            vendor="$(cat "${sysfs_dir}/manufacturer" 2>/dev/null || true)"
            model="$(cat "${sysfs_dir}/product" 2>/dev/null || true)"
            desc="${vendor}${vendor:+ }${model}"
        fi
        vid="${vid:-0000}"
        pid="${pid:-0000}"
        desc="$(_sanitize_text "${desc:-USB Device}")"
        [[ -z "$desc" ]] && desc="USB Device"

        # Fail closed if USB device cannot be identified in sysfs or udev
        if [[ -z "$sysfs_dir" && -z "$udev_out" ]]; then
            EXCLUDED_NOTES+=("Unidentified USB node excluded: ${bus_num}:${dev_num} (${dev_path}) — fail-closed safety")
            continue
        fi

        # Skip USB hubs / root hubs
        if usb_is_hub "$sysfs_dir" "$vid"; then
            continue
        fi

        # Strictly block host storage / disks
        if usb_is_storage_or_disk "$sysfs_dir" "$udev_out"; then
            EXCLUDED_NOTES+=("USB storage excluded: ${bus_num}:${dev_num} (${vid}:${pid} ${desc}) — host disks are blocked")
            continue
        fi

        # Strictly block USB device backing protected parent Wi-Fi interface
        if usb_backs_protected_iface "$sysfs_dir"; then
            EXCLUDED_NOTES+=("USB parent NIC excluded: ${bus_num}:${dev_num} (${vid}:${pid} ${desc}) — protected host uplink")
            continue
        fi

        local usb_sib_owner=""
        if usb_sib_owner="$(device_owner_in_sibling "$dev_path")"; then
            EXCLUDED_NOTES+=("USB device owned by sibling container '${usb_sib_owner}': ${bus_num}:${dev_num} (${vid}:${pid} ${desc}) — detach from ${usb_sib_owner} first")
            continue
        fi

        bt_tag="[USB]   "
        if usb_is_bluetooth "$sysfs_dir" "$udev_out" "$desc"; then
            bt_tag="[BT/USB]"
        fi

        local row
        row="$(printf '%s %s:%s  %s:%s  %s (%s)' \
            "$bt_tag" "$bus_num" "$dev_num" "$vid" "$pid" "$desc" "$dev_path")"
        CAND_TYPE+=("usb")
        CAND_KEY+=("$dev_path")
        CAND_META+=("${maj_dec}:${min_dec}|${vid}:${pid}|${desc}|${bus_num}:${dev_num}")
        CAND_LABEL+=("$row")
    done
}

# ------------------------------------------------------------------------------
# Container Inspection & Attached Device Discovery
# ------------------------------------------------------------------------------
container_exists() {
    command -v docker >/dev/null 2>&1 && docker container inspect "$PENTEST_CONTAINER" >/dev/null 2>&1
}

container_is_running() {
    container_exists && [[ "$(docker inspect -f '{{.State.Running}}' "$PENTEST_CONTAINER" 2>/dev/null || true)" == "true" ]]
}

container_pid() {
    docker inspect -f '{{.State.Pid}}' "$PENTEST_CONTAINER" 2>/dev/null || true
}

container_allows_major() {
    local major="$1"
    local priv rules
    priv="$(docker inspect -f '{{.HostConfig.Privileged}}' "$PENTEST_CONTAINER" 2>/dev/null || printf 'false')"
    [[ "$priv" == "true" ]] && return 0

    rules="$(docker inspect -f '{{range .HostConfig.DeviceCgroupRules}}{{.}} {{end}}' "$PENTEST_CONTAINER" 2>/dev/null || true)"
    if printf '%s\n' "$rules" | grep -Eq "(^|[[:space:]])[ca] (${major}|\*):\* ([rwm]*r[rwm]*w[rwm]*|[rwm]*w[rwm]*r[rwm]*)([[:space:]]|$)"; then
        return 0
    fi
    return 1
}

discover_attached_devices() {
    ATT_TYPE=()
    ATT_KEY=()
    ATT_LABEL=()

    container_is_running || return 0

    # 1. Wireless interfaces/PHYs inside container network namespace
    local line ifname phy_name
    local -a seen_phys=()
    # shellcheck disable=SC2016
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        ifname="${line%% *}"
        phy_name="${line#* }"
        [[ -n "$phy_name" ]] || continue
        if (( ${#seen_phys[@]} > 0 )) && _array_contains "$phy_name" "${seen_phys[@]}"; then
            continue
        fi
        seen_phys+=("$phy_name")
        ATT_TYPE+=("wifi")
        ATT_KEY+=("$phy_name")
        ATT_LABEL+=("$(printf '[Wi-Fi]  %-14s (%s) inside %s' "$ifname" "$phy_name" "$PENTEST_CONTAINER")")
    done < <(docker exec "$PENTEST_CONTAINER" sh -c '
        for d in /sys/class/net/*; do
            [ -e "$d/phy80211" ] || continue
            ifn="$(basename "$d")"
            phy="$(cat "$d/phy80211/name" 2>/dev/null || basename "$(readlink -f "$d/phy80211" 2>/dev/null)" 2>/dev/null || true)"
            [ -n "$phy" ] && printf "%s %s\n" "$ifn" "$phy"
        done
    ' 2>/dev/null || true)

    # 2. Tracked serial & USB nodes in ATTACHED_STATE_FILE
    local -a seen_devs=()
    local stype spath smaj sdesc
    while IFS='|' read -r stype spath smaj sdesc; do
        [[ -n "$stype" && -n "$spath" ]] || continue
        if docker exec "$PENTEST_CONTAINER" test -c "$spath" >/dev/null 2>&1; then
            seen_devs+=("$spath")
            local badge="[USB]   "
            [[ "$stype" == "serial" ]] && badge="[Serial]"
            ATT_TYPE+=("$stype")
            ATT_KEY+=("$spath")
            ATT_LABEL+=("$(printf '%s %-22s (%s) %s' "$badge" "$spath" "${smaj:-char}" "${sdesc:-}")")
        fi
    done < <(docker exec "$PENTEST_CONTAINER" cat "$ATTACHED_STATE_FILE" 2>/dev/null || true)

    # 3. Any untracked /dev/ttyUSB* or /dev/ttyACM* inside container
    local cdev
    # shellcheck disable=SC2016
    while IFS= read -r cdev; do
        [[ -n "$cdev" ]] || continue
        if (( ${#seen_devs[@]} > 0 )) && _array_contains "$cdev" "${seen_devs[@]}"; then
            continue
        fi
        seen_devs+=("$cdev")
        ATT_TYPE+=("serial")
        ATT_KEY+=("$cdev")
        ATT_LABEL+=("$(printf '[Serial] %-22s (char device inside %s)' "$cdev" "$PENTEST_CONTAINER")")
    done < <(docker exec "$PENTEST_CONTAINER" sh -c '
        for d in /dev/ttyUSB* /dev/ttyACM*; do
            [ -c "$d" ] && printf "%s\n" "$d"
        done
    ' 2>/dev/null || true)
}

# ------------------------------------------------------------------------------
# Read-only Summary Printer (--list / --dry-run)
# ------------------------------------------------------------------------------
print_discovery_summary() {
    print_section "KaliGhost USB / Hardware Passthrough"

    local cstate="${C_YELLOW}not created${C_RESET}"
    local cpid="-"
    if container_exists; then
        if container_is_running; then
            cpid="$(container_pid)"
            cstate="${C_GREEN}running${C_RESET} (PID ${cpid})"
        else
            cstate="${C_YELLOW}stopped${C_RESET}"
        fi
    fi

    table_row "Container" "${PENTEST_CONTAINER} (${cstate})"
    table_row "Container user" "${PENTEST_USER}"
    if (( ${#PROTECTED_IFACES[@]} > 0 )); then
        local prot_str="${PROTECTED_IFACES[*]}"
        if (( ${#PROTECTED_PHYS[@]} > 0 )); then
            prot_str="${prot_str} (${PROTECTED_PHYS[*]})"
        fi
        table_row "Protected parent" "${C_GREEN}${prot_str}${C_RESET} (strictly excluded)"
    else
        table_row "Protected parent" "${C_YELLOW}none detected${C_RESET}"
    fi

    if container_exists; then
        local -a cgroup_summary=()
        local m
        for m in 188 166 189; do
            if container_allows_major "$m"; then
                cgroup_summary+=("c:${m}=OK")
            else
                cgroup_summary+=("c:${m}=MISSING")
            fi
        done
        table_row "Device cgroup rules" "${cgroup_summary[*]}"
    fi

    print_section "Wi-Fi USB / Secondary Wireless Interfaces"
    local i found=0
    for (( i = 0; i < ${#CAND_TYPE[@]}; i++ )); do
        if [[ "${CAND_TYPE[$i]}" == "wifi" ]]; then
            printf '  %s•%s %s\n' "$C_ACCENT" "$C_RESET" "${CAND_LABEL[$i]}"
            found=1
        fi
    done
    if [[ "$found" -eq 0 ]]; then
        tag_info "No secondary wireless interfaces detected."
    fi

    print_section "Serial Ports / Programmable Hardware (Arduino / ESP32)"
    found=0
    for (( i = 0; i < ${#CAND_TYPE[@]}; i++ )); do
        if [[ "${CAND_TYPE[$i]}" == "serial" ]]; then
            printf '  %s•%s %s\n' "$C_ACCENT" "$C_RESET" "${CAND_LABEL[$i]}"
            found=1
        fi
    done
    if [[ "$found" -eq 0 ]]; then
        tag_info "No /dev/ttyUSB* or /dev/ttyACM* devices detected."
    fi

    print_section "Bluetooth & USB Devices (/dev/bus/usb)"
    found=0
    for (( i = 0; i < ${#CAND_TYPE[@]}; i++ )); do
        if [[ "${CAND_TYPE[$i]}" == "usb" ]]; then
            printf '  %s•%s %s\n' "$C_ACCENT" "$C_RESET" "${CAND_LABEL[$i]}"
            found=1
        fi
    done
    if [[ "$found" -eq 0 ]]; then
        tag_info "No attachable non-storage USB/Bluetooth devices detected."
    fi

    if (( ${#EXCLUDED_NOTES[@]} > 0 )); then
        print_section "Excluded for Safety"
        local note
        for note in "${EXCLUDED_NOTES[@]}"; do
            tag_ok "$note"
        done
    fi

    print_section "Currently Attached Inside Container (${PENTEST_CONTAINER})"
    if ! container_is_running; then
        tag_info "Container is not running; unable to inspect attached devices."
    elif (( ${#ATT_TYPE[@]} == 0 )); then
        tag_info "No passed-through Wi-Fi, serial, or USB devices currently attached."
    else
        for (( i = 0; i < ${#ATT_TYPE[@]}; i++ )); do
            printf '  %s•%s %s\n' "$C_GREEN" "$C_RESET" "${ATT_LABEL[$i]}"
        done
    fi

    if (( ${#SIBLING_ATT_LABELS[@]} > 0 )); then
        print_section "Attached Inside Sibling Container(s)"
        local s_lbl
        for s_lbl in "${SIBLING_ATT_LABELS[@]}"; do
            printf '  %s•%s %s\n' "$C_YELLOW" "$C_RESET" "$s_lbl"
        done
    fi
    printf '\n'
}

# ------------------------------------------------------------------------------
# Passthrough Execution: Attach & Detach
# ------------------------------------------------------------------------------
attach_wifi_phy() {
    local phy_name="$1"
    local cpid="$2"

    if [[ ! "$phy_name" =~ ^phy[0-9]+$ ]]; then
        tag_err "REFUSED: invalid Wi-Fi phy identifier '${phy_name}'."
        return 1
    fi

    # Hard safety guard right before privileged netns move
    if is_protected_phy "$phy_name"; then
        tag_err "REFUSED: ${phy_name} belongs to the protected host parent interface (${PROTECTED_IFACES[*]})."
        return 1
    fi

    local net_dir net_if if_phy
    for net_dir in /sys/class/net/*; do
        [[ -e "${net_dir}/phy80211" ]] || continue
        net_if="$(basename "$net_dir")"
        if_phy="$(resolve_phy_for_iface "$net_if" || true)"
        if [[ "$if_phy" == "$phy_name" ]] && is_protected_iface "$net_if"; then
            tag_err "REFUSED: ${phy_name} owns protected interface ${net_if}."
            return 1
        fi
    done

    command -v iw >/dev/null 2>&1 || { tag_err "Host tool 'iw' is required to move Wi-Fi phy into container."; return 1; }
    [[ -d "/sys/class/ieee80211/${phy_name}" ]] || { tag_err "Wi-Fi phy '${phy_name}' is no longer present on host."; return 1; }

    if run_root iw phy "$phy_name" set netns "$cpid"; then
        tag_ok "Moved ${phy_name} into ${PENTEST_CONTAINER} netns (PID ${cpid})."
        return 0
    fi
    tag_err "Failed to move ${phy_name} into ${PENTEST_CONTAINER} netns."
    return 1
}

detach_wifi_phy() {
    local phy_name="$1"
    local cpid="$2"

    if [[ ! "$phy_name" =~ ^phy[0-9]+$ ]]; then
        tag_err "REFUSED: invalid Wi-Fi phy identifier '${phy_name}'."
        return 1
    fi

    if ! command -v nsenter >/dev/null 2>&1 || ! command -v iw >/dev/null 2>&1; then
        tag_err "Host tools 'nsenter' and 'iw' are required to return ${phy_name} from container netns to host PID 1."
        return 1
    fi

    # Run host 'iw' inside the container's netns (keeping host PID namespace so PID 1 is host init)
    if run_root nsenter --net="/proc/${cpid}/ns/net" iw phy "$phy_name" set netns 1; then
        if [[ -d "/sys/class/ieee80211/${phy_name}" ]]; then
            tag_ok "Returned ${phy_name} from ${PENTEST_CONTAINER} back to host netns (PID 1)."
            return 0
        fi
        tag_err "nsenter/iw exited 0, but ${phy_name} did not reappear on host (/sys/class/ieee80211/${phy_name})."
        return 1
    fi

    tag_err "Failed to return ${phy_name} to host via nsenter/iw."
    return 1
}

attach_char_node() {
    local dtype="$1"
    local dev_path="$2"
    local desc="$3"

    # Strict allowlist: never allow block devices or arbitrary /dev paths
    case "$dtype" in
        serial)
            if [[ ! "$dev_path" =~ ^/dev/tty(USB|ACM)[0-9]+$ ]]; then
                tag_err "REFUSED: '${dev_path}' is not an allowed serial device path."
                return 1
            fi
            ;;
        usb)
            if [[ ! "$dev_path" =~ ^/dev/bus/usb/[0-9]{3}/[0-9]{3}$ ]]; then
                tag_err "REFUSED: '${dev_path}' is not an allowed /dev/bus/usb device path."
                return 1
            fi
            ;;
        *)
            tag_err "REFUSED: unknown char device type '${dtype}'."
            return 1
            ;;
    esac

    if [[ ! -c "$dev_path" || -b "$dev_path" ]]; then
        tag_err "REFUSED: '${dev_path}' is not a valid host character device."
        return 1
    fi

    # Prevent attaching a char node currently owned by a running sibling container
    discover_sibling_owned_devices
    local cur_sib_owner=""
    if cur_sib_owner="$(device_owner_in_sibling "$dev_path")"; then
        tag_err "REFUSED: '${dev_path}' is already attached to running container '${cur_sib_owner}'. Detach it there first."
        return 1
    fi

    local maj_hex min_hex maj_dec min_dec
    maj_hex="$(stat -c '%t' "$dev_path" 2>/dev/null || true)"
    min_hex="$(stat -c '%T' "$dev_path" 2>/dev/null || true)"
    [[ -n "$maj_hex" && -n "$min_hex" ]] || { tag_err "Could not read major:minor for ${dev_path}."; return 1; }
    maj_dec=$((16#$maj_hex))
    min_dec=$((16#$min_hex))

    if [[ "$maj_dec" -ne 188 && "$maj_dec" -ne 166 && "$maj_dec" -ne 189 ]]; then
        tag_err "REFUSED: major ${maj_dec} on ${dev_path} is outside allowed USB/serial majors (166, 188, 189)."
        return 1
    fi

    # Defense-in-depth TOCTOU re-check right before mknod for USB bus nodes
    if [[ "$dtype" == "usb" ]]; then
        local r_dev r_bus r_sysfs r_udev=""
        r_dev="$(basename "$dev_path")"
        r_bus="$(basename "$(dirname "$dev_path")")"
        if command -v udevadm >/dev/null 2>&1; then
            r_udev="$(udevadm info --query=property --name="$dev_path" 2>/dev/null || true)"
        fi
        r_sysfs="$(resolve_usb_sysfs_dir "$dev_path" "$r_bus" "$r_dev" || true)"
        if [[ -z "$r_sysfs" && -z "$r_udev" ]]; then
            tag_err "REFUSED: could not verify ${dev_path} in sysfs/udev right before passthrough."
            return 1
        fi
        if usb_is_storage_or_disk "$r_sysfs" "$r_udev"; then
            tag_err "REFUSED: ${dev_path} is a host storage/disk device."
            return 1
        fi
        if usb_backs_protected_iface "$r_sysfs"; then
            tag_err "REFUSED: ${dev_path} backs the protected host parent network interface."
            return 1
        fi
    fi

    desc="$(_sanitize_text "$desc")"

    local cgroup_ok=1
    if ! container_allows_major "$maj_dec"; then
        cgroup_ok=0
        tag_warn "Container '${PENTEST_CONTAINER}' lacks --device-cgroup-rule='c ${maj_dec}:* rmw'."
        tag_warn "The node will be created via mknod, but the kernel will deny open() until you recreate the container with:"
        printf '         %sscripts/init.sh --recreate%s  (or %skalighost setup%s)\n' \
            "$C_ACCENT" "$C_RESET" "$C_ACCENT" "$C_RESET"
    fi

    # shellcheck disable=SC2016
    if ! docker exec -u root "$PENTEST_CONTAINER" sh -eu -c '
        dtype="$1"
        dev_path="$2"
        maj="$3"
        min="$4"
        target_user="$5"
        state_file="$6"
        desc="$7"

        mkdir -p "$(dirname "$dev_path")"
        rm -f "$dev_path"
        mknod "$dev_path" c "$maj" "$min"

        grp=""
        if [ "$dtype" = "serial" ] && getent group dialout >/dev/null 2>&1; then
            grp="dialout"
            usermod -aG dialout "$target_user" >/dev/null 2>&1 || true
        elif [ "$dtype" = "serial" ] && getent group uucp >/dev/null 2>&1; then
            grp="uucp"
            usermod -aG uucp "$target_user" >/dev/null 2>&1 || true
        elif getent group plugdev >/dev/null 2>&1; then
            grp="plugdev"
            usermod -aG plugdev "$target_user" >/dev/null 2>&1 || true
        else
            grp="$(id -gn "$target_user" 2>/dev/null || printf "%s" "$target_user")"
        fi

        if id "$target_user" >/dev/null 2>&1; then
            chown "${target_user}:${grp}" "$dev_path"
            chmod 0660 "$dev_path"
        else
            chmod 0666 "$dev_path"
        fi

        touch "$state_file"
        tmp_state="${state_file}.tmp"
        grep -Fv "|${dev_path}|" "$state_file" > "$tmp_state" 2>/dev/null || true
        printf "%s|%s|%s:%s|%s\n" "$dtype" "$dev_path" "$maj" "$min" "$desc" >> "$tmp_state"
        mv "$tmp_state" "$state_file"
    ' _ "$dtype" "$dev_path" "$maj_dec" "$min_dec" "$PENTEST_USER" "$ATTACHED_STATE_FILE" "$desc"; then
        tag_err "Failed to create ${dev_path} (${maj_dec}:${min_dec}) inside ${PENTEST_CONTAINER}."
        return 1
    fi

    if [[ "$cgroup_ok" -eq 1 ]]; then
        tag_ok "Attached ${dev_path} (${maj_dec}:${min_dec}) inside ${PENTEST_CONTAINER} (owner=${PENTEST_USER}, mode=0660)."
    else
        tag_warn "Created ${dev_path} (${maj_dec}:${min_dec}) inside ${PENTEST_CONTAINER}, but recreate container to enable cgroup rule 'c ${maj_dec}:* rmw'."
    fi
    return 0
}

detach_char_node() {
    local dev_path="$1"

    if [[ ! "$dev_path" =~ ^/dev/tty(USB|ACM)[0-9]+$ && ! "$dev_path" =~ ^/dev/bus/usb/[0-9]{3}/[0-9]{3}$ ]]; then
        tag_err "REFUSED: '${dev_path}' is outside allowed detachable paths."
        return 1
    fi

    # shellcheck disable=SC2016
    if docker exec -u root "$PENTEST_CONTAINER" sh -eu -c '
        dev_path="$1"
        state_file="$2"
        rm -f "$dev_path"
        if [ -f "$state_file" ]; then
            tmp_state="${state_file}.tmp"
            grep -Fv "|${dev_path}|" "$state_file" > "$tmp_state" 2>/dev/null || true
            mv "$tmp_state" "$state_file"
        fi
    ' _ "$dev_path" "$ATTACHED_STATE_FILE"; then
        tag_ok "Detached ${dev_path} from ${PENTEST_CONTAINER}."
        return 0
    fi
    tag_err "Failed to detach ${dev_path} from ${PENTEST_CONTAINER}."
    return 1
}

# ------------------------------------------------------------------------------
# Interactive Flows: Container Startup, Attach Plan, Detach Plan
# ------------------------------------------------------------------------------
ensure_container_running_interactive() {
    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
        die "Docker daemon is not reachable."
    fi

    if ! container_exists; then
        die "Container '${PENTEST_CONTAINER}' does not exist. Run 'kalighost setup' or 'scripts/init.sh' first."
    fi

    if container_is_running; then
        return 0
    fi

    tag_warn "Container '${PENTEST_CONTAINER}' is currently stopped."
    if [[ "$DRY_RUN" -eq 1 ]]; then
        tag_info "[DRY-RUN] Would ask whether to start '${PENTEST_CONTAINER}' before attaching devices."
        return 1
    fi

    if ! confirm_menu "Start container '${PENTEST_CONTAINER}' now?" "Y"; then
        tag_info "Aborted. Start '${PENTEST_CONTAINER}' with 'kalighost start' (or 'pentest') first."
        exit 0
    fi

    local start_target="${KALIGHOST_PROFILE:-$PENTEST_CONTAINER}"
    if [[ -x "$INSTALLED_CLI" ]]; then
        "$INSTALLED_CLI" start --target "$start_target"
    elif [[ -x "${SCRIPT_DIR}/../kalighost.sh" ]]; then
        "${SCRIPT_DIR}/../kalighost.sh" start --target "$start_target"
    elif [[ -r "${SCRIPT_DIR}/pentest.sh" ]]; then
        # shellcheck disable=SC1091
        _KALIGHOST_INTERNAL_RUNTIME=1 source "${SCRIPT_DIR}/pentest.sh"
        _KALIGHOST_INTERNAL_RUNTIME=1 pentest
    else
        docker start "$PENTEST_CONTAINER" >/dev/null
    fi

    if ! container_is_running; then
        die "Container '${PENTEST_CONTAINER}' failed to enter running state."
    fi
    tag_ok "Container '${PENTEST_CONTAINER}' is running."
}

run_attach_flow() {
    if (( ${#CAND_TYPE[@]} == 0 )); then
        tag_info "No secondary Wi-Fi, serial, or non-storage USB/Bluetooth devices available to attach."
        return 0
    fi

    local allow_detach=0
    (( ${#ATT_TYPE[@]} > 0 )) && allow_detach=1

    print_section "Select Host Devices to Pass into ${PENTEST_CONTAINER}"
    if ! select_multi_menu "Choose device(s) to attach:" "$allow_detach" "${CAND_LABEL[@]}"; then
        tag_info "Cancelled by user."
        return 0
    fi

    if [[ "$MULTI_ACTION" == "detach" ]]; then
        run_detach_flow
        return $?
    fi

    if (( ${#MULTI_SELECTED_INDICES[@]} == 0 )); then
        tag_info "No devices selected. Nothing to do."
        return 0
    fi

    local cpid
    cpid="$(container_pid)"
    [[ "$cpid" =~ ^[0-9]+$ && "$cpid" -gt 1 ]] || die "Could not determine PID of running container '${PENTEST_CONTAINER}'."

    print_section "Execution Plan"
    tag_plan "Attach ${#MULTI_SELECTED_INDICES[@]} device(s) to container '${PENTEST_CONTAINER}' (PID ${cpid}, user ${PENTEST_USER}):"

    local idx dtype dkey dmeta ddesc dmaj
    local need_sudo=0
    local missing_cgroup_majors=()
    for idx in "${MULTI_SELECTED_INDICES[@]}"; do
        dtype="${CAND_TYPE[$idx]}"
        dkey="${CAND_KEY[$idx]}"
        dmeta="${CAND_META[$idx]}"
        case "$dtype" in
            wifi)
                need_sudo=1
                table_row "Wi-Fi netns" "${CAND_LABEL[$idx]}"
                table_row "  Action" "sudo iw phy ${dkey} set netns ${cpid}"
                ;;
            serial|usb)
                dmaj="${dmeta%%:*}"
                table_row "Char passthrough" "${CAND_LABEL[$idx]}"
                table_row "  Action" "mknod ${dkey} (${dmeta%%|*}) + chown ${PENTEST_USER} + chmod 0660"
                if ! container_allows_major "$dmaj"; then
                    if (( ${#missing_cgroup_majors[@]} == 0 )) || ! _array_contains "$dmaj" "${missing_cgroup_majors[@]}"; then
                        missing_cgroup_majors+=("$dmaj")
                    fi
                fi
                ;;
        esac
    done

    if (( ${#PROTECTED_IFACES[@]} > 0 )); then
        table_row "Protected untouched" "${PROTECTED_IFACES[*]} + all host block/disk devices"
    fi

    if (( ${#missing_cgroup_majors[@]} > 0 )); then
        printf '\n'
        tag_warn "Container '${PENTEST_CONTAINER}' is missing --device-cgroup-rule for major(s): ${missing_cgroup_majors[*]}."
        tag_info "Recreate once with 'scripts/init.sh --recreate' so the container kernel cgroup allows hot-plugged serial/USB I/O."
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '\n'
        tag_info "[DRY-RUN] No devices were passed."
        return 0
    fi

    printf '\n'
    if ! confirm_menu "Apply this device passthrough plan?" "N"; then
        tag_info "Cancelled. No devices were modified."
        return 0
    fi

    if [[ "$need_sudo" -eq 1 && "${EUID}" -ne 0 ]]; then
        sudo -v || die "sudo authentication failed."
    fi

    print_section "Applying Device Passthrough"
    local failures=0
    for idx in "${MULTI_SELECTED_INDICES[@]}"; do
        dtype="${CAND_TYPE[$idx]}"
        dkey="${CAND_KEY[$idx]}"
        dmeta="${CAND_META[$idx]}"
        case "$dtype" in
            wifi)
                attach_wifi_phy "$dkey" "$cpid" || failures=$((failures + 1))
                ;;
            serial|usb)
                # Extract description from metadata field 3
                ddesc="$(printf '%s' "$dmeta" | cut -d'|' -f3)"
                attach_char_node "$dtype" "$dkey" "$ddesc" || failures=$((failures + 1))
                ;;
        esac
    done

    if [[ "$failures" -gt 0 ]]; then
        tag_warn "Completed with ${failures} error(s)."
        return 1
    fi
    tag_ok "All selected devices passed into ${PENTEST_CONTAINER}."
}

run_detach_flow() {
    discover_attached_devices

    if (( ${#ATT_TYPE[@]} == 0 )); then
        tag_info "No attached Wi-Fi, serial, or USB devices found inside '${PENTEST_CONTAINER}'."
        return 0
    fi

    print_section "Select Attached Devices to Return / Detach"
    if ! select_multi_menu "Choose device(s) to detach from ${PENTEST_CONTAINER}:" "0" "${ATT_LABEL[@]}"; then
        tag_info "Cancelled by user."
        return 0
    fi

    if (( ${#MULTI_SELECTED_INDICES[@]} == 0 )); then
        tag_info "No devices selected. Nothing to do."
        return 0
    fi

    local cpid
    cpid="$(container_pid)"
    [[ "$cpid" =~ ^[0-9]+$ && "$cpid" -gt 1 ]] || die "Could not determine PID of running container '${PENTEST_CONTAINER}'."

    print_section "Execution Plan"
    tag_plan "Detach ${#MULTI_SELECTED_INDICES[@]} device(s) from '${PENTEST_CONTAINER}':"

    local idx dtype dkey need_sudo=0
    for idx in "${MULTI_SELECTED_INDICES[@]}"; do
        dtype="${ATT_TYPE[$idx]}"
        dkey="${ATT_KEY[$idx]}"
        case "$dtype" in
            wifi)
                need_sudo=1
                table_row "Return Wi-Fi phy" "${ATT_LABEL[$idx]}"
                table_row "  Action" "sudo nsenter --net=/proc/${cpid}/ns/net iw phy ${dkey} set netns 1"
                ;;
            serial|usb)
                table_row "Remove device node" "${ATT_LABEL[$idx]}"
                table_row "  Action" "docker exec -u root ${PENTEST_CONTAINER} rm -f ${dkey}"
                ;;
        esac
    done

    if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '\n'
        tag_info "[DRY-RUN] No devices were detached."
        return 0
    fi

    printf '\n'
    if ! confirm_menu "Apply this detach plan?" "N"; then
        tag_info "Cancelled. No devices were modified."
        return 0
    fi

    if [[ "$need_sudo" -eq 1 && "${EUID}" -ne 0 ]]; then
        sudo -v || die "sudo authentication failed."
    fi

    print_section "Detaching Devices"
    local failures=0
    for idx in "${MULTI_SELECTED_INDICES[@]}"; do
        dtype="${ATT_TYPE[$idx]}"
        dkey="${ATT_KEY[$idx]}"
        case "$dtype" in
            wifi)
                detach_wifi_phy "$dkey" "$cpid" || failures=$((failures + 1))
                ;;
            serial|usb)
                detach_char_node "$dkey" || failures=$((failures + 1))
                ;;
        esac
    done

    if [[ "$failures" -gt 0 ]]; then
        tag_warn "Completed with ${failures} error(s)."
        return 1
    fi
    tag_ok "All selected devices detached."
}

# ------------------------------------------------------------------------------
# Argument Parsing & Entrypoint
# ------------------------------------------------------------------------------
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --list|-l)
                LIST_ONLY=1
                shift
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            --detach|-d)
                DETACH_MODE=1
                shift
                ;;
            --yes|-y)
                ASSUME_YES=1
                shift
                ;;
            --no-color)
                NO_COLOR_FLAG=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "Unknown option: $1 (use 'kalighost usb --help' for usage)"
                ;;
        esac
    done
}

main() {
    parse_args "$@"
    init_colors

    discover_protected_interfaces
    discover_sibling_owned_devices
    discover_host_devices
    discover_attached_devices

    if [[ "$LIST_ONLY" -eq 1 ]]; then
        print_discovery_summary
        exit 0
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        print_discovery_summary
        tag_plan "[DRY-RUN] Interactive selector would offer ${#CAND_TYPE[@]} attachable host device(s) and ${#ATT_TYPE[@]} detachable container device(s)."
        tag_info "[DRY-RUN] No container state or host devices were modified."
        exit 0
    fi

    ensure_container_running_interactive
    discover_attached_devices

    if [[ ! -t 0 || ! -t 1 ]]; then
        print_discovery_summary
        tag_warn "Non-interactive terminal detected; run 'kalighost usb' in an interactive TTY to select devices, or use '--list'."
        exit 0
    fi

    if [[ "$DETACH_MODE" -eq 1 ]]; then
        run_detach_flow
        exit $?
    fi

    if (( ${#ATT_TYPE[@]} > 0 && ${#CAND_TYPE[@]} > 0 )); then
        print_section "KaliGhost USB / Hardware Passthrough (${PENTEST_CONTAINER})"
        if (( ${#PROTECTED_IFACES[@]} > 0 )); then
            tag_ok "Protected host parent excluded: ${PROTECTED_IFACES[*]}"
        fi
        if ! select_single_menu "Choose action:" 0 \
            "Attach host devices to ${PENTEST_CONTAINER} (${#CAND_TYPE[@]} available)" \
            "Detach / return devices to host (${#ATT_TYPE[@]} attached)" \
            "Exit"; then
            tag_info "Cancelled by user."
            exit 0
        fi
        case "$MENU_SELECTED_IDX" in
            0) run_attach_flow ;;
            1) run_detach_flow ;;
            *) tag_info "Exited without changes." ;;
        esac
    elif (( ${#ATT_TYPE[@]} > 0 && ${#CAND_TYPE[@]} == 0 )); then
        run_detach_flow
    else
        if (( ${#PROTECTED_IFACES[@]} > 0 )); then
            tag_ok "Protected host parent excluded: ${PROTECTED_IFACES[*]}"
        fi
        run_attach_flow
    fi
}

main "$@"
