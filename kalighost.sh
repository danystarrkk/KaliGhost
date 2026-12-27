#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH="${SCRIPT_DIR}/${SCRIPT_NAME}"

readonly LOCAL_BIN_DIR="${KALIGHOST_BIN_DIR:-${HOME}/.local/bin}"
readonly INSTALLED_CLI="${LOCAL_BIN_DIR}/kalighost"
readonly DATA_DIR="${KALIGHOST_DATA_DIR:-${HOME}/.local/share/kalighost}"
readonly INSTALLED_SCRIPTS_DIR="${DATA_DIR}/scripts"

if [[ -f "${SCRIPT_DIR}/scripts/init.sh" ]]; then
    RUNTIME_DIR="$SCRIPT_DIR"
    SOURCE_REPO_DIR="$SCRIPT_DIR"
else
    RUNTIME_DIR="$DATA_DIR"
    SOURCE_REPO_DIR=""
fi
readonly RUNTIME_DIR
readonly SOURCE_REPO_DIR

readonly INIT_SCRIPT="${RUNTIME_DIR}/scripts/init.sh"
readonly PENTEST_SCRIPT="${RUNTIME_DIR}/scripts/pentest.sh"
readonly WIFI_BRIDGE_SCRIPT="${RUNTIME_DIR}/scripts/wifi-bridge.sh"
readonly USB_SCRIPT="${RUNTIME_DIR}/scripts/usb-passthrough.sh"
readonly PERSISTENT_PENTEST_SCRIPT="${INSTALLED_SCRIPTS_DIR}/pentest.sh"
readonly PERSISTENT_POSIX_SCRIPT="${INSTALLED_SCRIPTS_DIR}/pentest-posix.sh"
readonly INSTALLED_WIFI_BIN="/usr/local/sbin/wifi-bridge"

readonly CONFIG_DIR="${KALIGHOST_CONFIG_DIR:-${HOME}/.config/kalighost}"
readonly CONFIG_FILE="${KALIGHOST_CONFIG_FILE:-${CONFIG_DIR}/env}"
readonly PROFILES_DIR="${CONFIG_DIR}/profiles"
readonly QEMU_DISPATCHER="/etc/NetworkManager/dispatcher.d/99-qemu-wifi-bridge"
readonly KALIGHOST_DISPATCHER="/etc/NetworkManager/dispatcher.d/99-zz-kalighost-wifi-bridge"
readonly LEGACY_DISPATCHER="/etc/NetworkManager/dispatcher.d/99-zz-dockerhack-wifi-bridge"
readonly LEGACY_CONFIG_DIR="${HOME}/.config/dockerhack"
readonly LEGACY_CONTAINER_NAME="kali-box"

# Global flags
DRY_RUN=0
ASSUME_YES=0
NO_COLOR_FLAG=0
VERBOSE=0
TARGET_SELECTOR=""
TARGET_ALL=0
CLI_AUR_HELPER=""
SUBCMD=""
SUBCMD_ARGS=()
RESOLVED_TARGETS=()
ACTIVE_PROFILE=""
ACTIVE_PROFILE_FILE=""

# Terminal cleanup state
_CURSOR_HIDDEN=0
_ORIG_STTY=""
_SPINNER_PID=""
_SPINNER_TMP=""
MENU_SELECTED_IDX=0

_restore_menu_tty() {
    if [[ -n "${_ORIG_STTY:-}" ]]; then
        stty "$_ORIG_STTY" 2>/dev/null || stty sane 2>/dev/null || true
        _ORIG_STTY=""
    fi
    if [[ "${_CURSOR_HIDDEN:-0}" -eq 1 ]]; then
        tput cnorm 2>/dev/null || printf '\033[?25h' || true
        _CURSOR_HIDDEN=0
    fi
}

_cleanup_on_exit() {
    if [[ -n "${_SPINNER_PID:-}" ]]; then
        kill "$_SPINNER_PID" 2>/dev/null || true
        _SPINNER_PID=""
    fi
    if [[ -n "${_SPINNER_TMP:-}" && -f "$_SPINNER_TMP" ]]; then
        rm -f "$_SPINNER_TMP" 2>/dev/null || true
        _SPINNER_TMP=""
    fi
    _restore_menu_tty
}

_handle_sigint() {
    _cleanup_on_exit
    printf '\n'
    printf '  [INFO] Cancelled by user.\n'
    exit 130
}
trap _cleanup_on_exit EXIT TERM
trap _handle_sigint INT

# Capture caller-supplied CLI environment overrides before loading config.
# Ignore stale ambient PENTEST_* exports inherited from legacy pre-multi-profile
# pentest.sh shell sessions (identified by PENTEST_WIFI_BRIDGE_SCRIPT being set).
_CLI_BASE_DISTRO="${BASE_DISTRO:-}"
_CLI_AUR_HELPER="${AUR_HELPER:-}"
_CLI_PARENT_IFACE="${PARENT_IFACE:-}"
if [[ -z "${PENTEST_WIFI_BRIDGE_SCRIPT:-}" ]]; then
    _CLI_PENTEST_USER="${PENTEST_USER:-}"
    _CLI_USER_SHELL="${USER_SHELL:-}"
    _CLI_PENTEST_CONTAINER="${PENTEST_CONTAINER:-}"
    _CLI_PENTEST_HOSTNAME="${PENTEST_HOSTNAME:-}"
    _CLI_PENTEST_NETWORK="${PENTEST_NETWORK:-}"
    _CLI_PENTEST_IMAGE="${PENTEST_IMAGE:-}"
    _CLI_WORKSPACE_DIR="${WORKSPACE_DIR:-}"
    _CLI_WORKSPACE_DIR_SET=0
    [[ -n "${WORKSPACE_DIR+x}" ]] && _CLI_WORKSPACE_DIR_SET=1
else
    _CLI_PENTEST_USER=""
    _CLI_USER_SHELL=""
    _CLI_PENTEST_CONTAINER=""
    _CLI_PENTEST_HOSTNAME=""
    _CLI_PENTEST_NETWORK=""
    _CLI_PENTEST_IMAGE=""
    _CLI_WORKSPACE_DIR=""
    _CLI_WORKSPACE_DIR_SET=0
fi

# ------------------------------------------------------------------------------
# Dark Matte Visual Identity (Truecolor -> 256-color -> ANSI -> Plain fallback)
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
        # Dark matte truecolor palette
        C_SLATE=$'\033[38;2;75;85;99m'       # #4B5563 borders & labels
        C_MUTED=$'\033[38;2;148;163;184m'    # #94A3B8 secondary text
        C_ACCENT=$'\033[38;2;95;168;211m'    # #5FA8D3 steel blue accent
        C_GREEN=$'\033[38;2;115;201;145m'    # #73C991 soft sage green
        C_YELLOW=$'\033[38;2;229;192;123m'   # #E5C07B soft amber
        C_RED=$'\033[38;2;224;108;117m'      # #E06C75 muted coral red
        C_HILITE=$'\033[48;2;31;41;55m'      # #1F2937 dark slate active row
    elif [[ "${TERM:-}" == *256color* ]] || (( $(tput colors 2>/dev/null || echo 8) >= 256 )); then
        # Dark matte 256-color palette
        C_SLATE=$'\033[38;5;242m'
        C_MUTED=$'\033[38;5;248m'
        C_ACCENT=$'\033[38;5;74m'
        C_GREEN=$'\033[38;5;108m'
        C_YELLOW=$'\033[38;5;180m'
        C_RED=$'\033[38;5;167m'
        C_HILITE=$'\033[48;5;236m'
    else
        # Clean basic ANSI fallback
        C_SLATE=$'\033[90m'
        C_MUTED=$'\033[2m'
        C_ACCENT=$'\033[36m'
        C_GREEN=$'\033[32m'
        C_YELLOW=$'\033[33m'
        C_RED=$'\033[31m'
        C_HILITE=$'\033[7m'
    fi
}

print_banner() {
    local -a braille=(
        '⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢀⣴⣾⠿⠿⠿⠿⠿⠿⠿⠿⢷⣦⣀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣠⣴⡿⠋⠁⠀⠀⠀⠀⠀⠀⠀⠀⠀⠙⢿⣷⣄⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣠⣾⡿⠋⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠉⠻⣿⣤⡀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣸⡿⠁⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠈⢻⣷⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢠⣿⡇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠘⣿⡇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠉⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢻⣷⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣤⡄⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠘⣿⡆⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸⣿⠁⠀⠀⠀⠀⠀⣀⣠⣤⣶⣶⣶⣶⣶⣶⣤⣄⣀⠀⠀⠀⠀⠀⠀⢿⣷⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣿⣏⠀⠀⣤⣴⣾⣿⠿⠛⠉⠁⠀⠀⠀⠀⠀⠉⠛⠻⢿⣷⣶⣤⡄⠀⢸⣿⡆⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠙⣿⣆⠀⠉⠉⣿⣿⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸⣿⠈⠉⠁⢠⣾⠟⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⠀⠀⠀⢀⣀⣤⣼⣿⣧⡀⠀⢻⣿⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸⣿⠀⠀⣰⣿⣿⣤⣀⣀⠀⠀⠀⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⠀⣰⣾⠟⠛⠋⠉⠈⢻⣷⡄⠘⣿⣆⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣠⣿⠏⢀⣼⡿⠁⠉⠉⠛⠻⢿⣦⠀⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⣰⣿⠃⠀⣀⣀⣀⣀⣀⣹⣿⣆⣈⣿⣷⣦⣄⣀⣀⣀⣀⣠⣤⣾⣿⣋⣠⣾⣟⣀⣀⣀⣀⣀⡀⠈⢿⣧⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⢠⣿⠃⢰⣿⠟⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⣿⡇⠈⢿⣆⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⢠⣿⠏⠀⢸⣿⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣿⡇⠀⠘⣿⣆⠀⠀⠀⠀'
        '⠀⠀⠀⢠⣿⡟⠀⠀⢸⣿⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣠⣴⣶⠿⠿⣷⣶⣄⡀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣿⡇⠀⠀⠸⣿⣆⠀⠀⠀'
        '⠀⠀⢀⣾⡟⠀⠀⠀⢸⣿⠀⠀⠀⠀⠀⠀⠀⠀⠀⢠⣾⡟⠉⠀⠀⠀⠀⠈⠻⣿⣆⠀⠀⠀⠀⠀⠀⠀⠀⠀⣿⡇⠀⠀⠀⠹⣿⡄⠀⠀'
        '⠀⢀⣾⡟⠀⠀⠀⠀⢸⣿⠀⠀⠀⠀⠀⠀⠀⠀⠀⣿⡏⠀⣴⣄⠀⠀⣠⣤⡄⠸⣿⡄⠀⠀⠀⠀⠀⠀⠀⠀⣿⡇⠀⠀⠀⠀⠹⣿⡄⠀'
        '⠀⣼⡟⠀⠀⠀⠀⠀⢸⣿⠀⠀⠀⠀⠀⠀⠀⠀⠀⣿⣇⠀⠈⠻⠇⠐⠿⠋⠀⢠⣿⠇⠀⠀⠀⠀⠀⠀⠀⠀⣿⡇⠀⠀⠀⠀⠀⠹⣷⡀'
        '⢸⣿⠁⠀⠀⠀⠀⠀⢸⣿⠀⠀⠀⠀⠀⠀⠀⠀⠀⠘⠿⣷⣦⡄⠀⠀⠀⣤⣶⡿⠋⠀⠀⠀⠀⠀⠀⠀⠀⠀⣿⡇⠀⠀⠀⠀⠀⠀⣿⡧'
        '⠈⠻⣷⣦⡀⠀⠀⠀⢸⣿⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢿⣷⣤⣤⣴⣿⠃⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣿⡇⠀⠀⠀⢀⣠⣾⡿⠃'
        '⠀⠀⠈⠙⢿⣷⣄⡀⢸⣿⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠉⠉⠉⠉⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣿⡇⠀⣠⣴⡿⠛⠁⠀⠀'
        '⠀⠀⠀⠀⠀⠈⠻⢿⣾⣿⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⠀⠀⢀⣀⣀⣀⣿⣿⣿⠟⠉⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⠀⠀⢹⣿⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠛⠀⠀⠘⠛⠛⠛⣿⡟⠀⠀⠀⠀⠀⠀⠀⠀'
        '⠀⠀⠀⠀⠀⠀⠀⠀⠸⣿⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣶⣿⠇⠀⠀⠀⠀⠀⠀⠀⠀'
    )

    local cols=80
    if [[ -t 1 ]]; then
        cols="$(tput cols 2>/dev/null || echo 80)"
    fi

    local i
    if (( cols >= 114 )); then
        local -a right_col=()
        for (( i = 0; i < 25; i++ )); do
            right_col+=("")
        done
        right_col[8]='        _  __     _ _  ____ _               _        '
        right_col[9]='       | |/ /__ _| (_)/ ___| |__   ___  ___| |_      '
        right_col[10]="       | ' // _\` | | | |  _| '_ \\ / _ \\/ __| __|     "
        right_col[11]='       | . \ (_| | | | |_| | | | | (_) \__ \ |_      '
        right_col[12]='       |_|\_\__,_|_|_|\____|_| |_|\___/|___/\__|     '
        right_col[14]='  ─────────────────────────────────────────────────────  '
        right_col[16]='Kali & Arch/BlackArch macvlan · L2 Wi-Fi MAC-NAT · VPN  '

        printf '%s╭───────────────────────────────────────────────────────────────────────────────────────────────────────────────╮%s\n' "$C_SLATE" "$C_RESET"
        for (( i = 0; i < 25; i++ )); do
            local rtext="${right_col[$i]}"
            local rcolor="$C_MUTED"
            if (( i >= 8 && i <= 12 )); then
                rcolor="${C_BOLD}${C_ACCENT}"
            elif (( i == 14 )); then
                rcolor="$C_SLATE"
            fi
            printf '%s│%s %s%s%s  %s%-57s%s %s│%s\n' \
                "$C_SLATE" "$C_RESET" "$C_ACCENT" "${braille[$i]}" "$C_RESET" \
                "$rcolor" "$rtext" "$C_RESET" "$C_SLATE" "$C_RESET"
        done
        printf '%s╰───────────────────────────────────────────────────────────────────────────────────────────────────────────────╯%s\n' "$C_SLATE" "$C_RESET"
    else
        printf '%s╭──────────────────────────────────────────────────────────────╮%s\n' "$C_SLATE" "$C_RESET"
        for (( i = 0; i < 25; i++ )); do
            printf '%s│%s      %s%s%s      %s│%s\n' \
                "$C_SLATE" "$C_RESET" "$C_ACCENT" "${braille[$i]}" "$C_RESET" "$C_SLATE" "$C_RESET"
        done
        printf '%s│%s                                                              %s│%s\n' "$C_SLATE" "$C_RESET" "$C_SLATE" "$C_RESET"
        printf '%s│%s           %s _  __     _ _  ____ _               _   %s          %s│%s\n' "$C_SLATE" "$C_RESET" "${C_BOLD}${C_ACCENT}" "$C_RESET" "$C_SLATE" "$C_RESET"
        printf '%s│%s           %s| |/ /__ _| (_)/ ___| |__   ___  ___| |_ %s          %s│%s\n' "$C_SLATE" "$C_RESET" "${C_BOLD}${C_ACCENT}" "$C_RESET" "$C_SLATE" "$C_RESET"
        printf '%s│%s           %s| '\'' // _` | | | |  _| '\''_ \\ / _ \\/ __| __|%s          %s│%s\n' "$C_SLATE" "$C_RESET" "${C_BOLD}${C_ACCENT}" "$C_RESET" "$C_SLATE" "$C_RESET"
        printf '%s│%s           %s| . \\ (_| | | | |_| | | | | (_) \\__ \\ |_ %s          %s│%s\n' "$C_SLATE" "$C_RESET" "${C_BOLD}${C_ACCENT}" "$C_RESET" "$C_SLATE" "$C_RESET"
        printf '%s│%s           %s|_|\\_\\__,_|_|_|\\____|_| |_|\\___/|___/\\__|%s          %s│%s\n' "$C_SLATE" "$C_RESET" "${C_BOLD}${C_ACCENT}" "$C_RESET" "$C_SLATE" "$C_RESET"
        printf '%s│%s                                                              %s│%s\n' "$C_SLATE" "$C_RESET" "$C_SLATE" "$C_RESET"
        printf '%s│%s  %sKali & Arch/BlackArch macvlan · L2 Wi-Fi MAC-NAT · VPN%s      %s│%s\n' "$C_SLATE" "$C_RESET" "$C_MUTED" "$C_RESET" "$C_SLATE" "$C_RESET"
        printf '%s╰──────────────────────────────────────────────────────────────╯%s\n' "$C_SLATE" "$C_RESET"
    fi
}

print_section() {
    local title="$1"
    printf '\n%s── %s%s %s──────────────────────────────────────────────%s\n' \
        "$C_SLATE" "${C_BOLD}${C_ACCENT}" "$title" "$C_SLATE" "$C_RESET"
}

render_screen() {
    local context_line="${1:-}"
    if [[ "$DRY_RUN" -eq 0 && -t 1 ]]; then
        printf '\033[H\033[2J'
    fi
    print_banner
    if [[ -n "$context_line" ]]; then
        printf '  %s%s%s\n' "$C_MUTED" "$context_line" "$C_RESET"
    fi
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

# ------------------------------------------------------------------------------
# Braille Spinner (auto-disabled on --dry-run or non-TTY)
# ------------------------------------------------------------------------------
run_with_spinner() {
    local label="$1"
    shift

    if [[ "$DRY_RUN" -eq 1 || ! -t 1 ]]; then
        local out_tmp rc=0
        out_tmp="$(mktemp)"
        if "$@" >"$out_tmp" 2>&1; then
            tag_ok "$label"
            rm -f "$out_tmp"
            return 0
        else
            rc=$?
        fi
        tag_err "$label"
        if [[ -s "$out_tmp" ]]; then
            sed 's/^/         /' "$out_tmp" >&2
        fi
        rm -f "$out_tmp"
        return "$rc"
    fi

    local -a frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
    local start_ts=$SECONDS
    local idx=0
    local rc=0

    _SPINNER_TMP="$(mktemp)"
    "$@" >"$_SPINNER_TMP" 2>&1 &
    _SPINNER_PID=$!

    printf '\033[?25l'
    _CURSOR_HIDDEN=1

    while kill -0 "$_SPINNER_PID" 2>/dev/null; do
        local elapsed=$(( SECONDS - start_ts ))
        printf '\r\033[K  %s%s%s %s %s(%ds)%s' \
            "$C_ACCENT" "${frames[$idx]}" "$C_RESET" "$label" "$C_SLATE" "$elapsed" "$C_RESET"
        idx=$(( (idx + 1) % ${#frames[@]} ))
        sleep 0.08
    done

    if wait "$_SPINNER_PID"; then
        rc=0
    else
        rc=$?
    fi
    _SPINNER_PID=""

    printf '\033[?25h'
    _CURSOR_HIDDEN=0

    local total_elapsed=$(( SECONDS - start_ts ))
    if [[ "$rc" -eq 0 ]]; then
        printf '\r\033[K  %s[OK]%s   %s %s(%ds)%s\n' \
            "${C_BOLD}${C_GREEN}" "$C_RESET" "$label" "$C_SLATE" "$total_elapsed" "$C_RESET"
        rm -f "$_SPINNER_TMP"
        _SPINNER_TMP=""
        return 0
    fi

    printf '\r\033[K  %s[ERR]%s  %s %s(%ds)%s\n' \
        "${C_BOLD}${C_RED}" "$C_RESET" "$label" "$C_SLATE" "$total_elapsed" "$C_RESET"
    if [[ -s "$_SPINNER_TMP" ]]; then
        sed 's/^/         /' "$_SPINNER_TMP" >&2
    fi
    rm -f "$_SPINNER_TMP"
    _SPINNER_TMP=""
    return "$rc"
}

# ------------------------------------------------------------------------------
# Pure-Bash Interactive Arrow-Key Selector (↑/↓ + Enter, Esc/q/Ctrl+C cancel)
# ------------------------------------------------------------------------------
select_menu() {
    local prompt="$1"
    local default_idx="$2"
    shift 2
    local -a options=("$@")
    local count="${#options[@]}"

    (( count > 0 )) || die "Internal error: select_menu called with 0 options."
    if (( default_idx < 0 || default_idx >= count )); then
        default_idx=0
    fi

    # Non-interactive / dry-run / --yes fallback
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

    _draw_menu_rows() {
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

    _draw_menu_rows

    while true; do
        if ! IFS= read -rsn1 key; then
            _restore_menu_tty
            printf '\n'
            tag_info "Cancelled by user."
            exit 130
        fi

        if [[ "$key" == $'\x03' ]]; then
            # Explicit Ctrl+C byte (\x03)
            _restore_menu_tty
            printf '\n'
            tag_info "Cancelled by user."
            exit 130
        elif [[ "$key" == $'\x1b' ]]; then
            # Read arrow-key remainder with short timeout; empty seq means bare Esc
            seq=""
            IFS= read -rsn2 -t 0.05 seq || true
            if [[ -z "$seq" ]]; then
                _restore_menu_tty
                printf '\n'
                tag_info "Cancelled by user."
                exit 130
            fi
            case "$seq" in
                '[A'|'OA')
                    selected=$(( (selected - 1 + count) % count ))
                    ;;
                '[B'|'OB')
                    selected=$(( (selected + 1) % count ))
                    ;;
                *)
                    continue
                    ;;
            esac
        elif [[ "$key" == "" ]]; then
            _restore_menu_tty
            MENU_SELECTED_IDX="$selected"
            return 0
        elif [[ "$key" == "k" || "$key" == "K" ]]; then
            selected=$(( (selected - 1 + count) % count ))
        elif [[ "$key" == "j" || "$key" == "J" ]]; then
            selected=$(( (selected + 1) % count ))
        elif [[ "$key" == "q" || "$key" == "Q" ]]; then
            _restore_menu_tty
            printf '\n'
            tag_info "Cancelled by user."
            exit 130
        else
            continue
        fi

        printf '\033[%dA' "$count"
        _draw_menu_rows
    done
}

# Confirmation built on top of select_menu (Yes / No with safe default preselected)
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

    if ! select_menu "$prompt" "$default_idx" "Yes" "No"; then
        return 1
    fi
    [[ "$MENU_SELECTED_IDX" -eq 0 ]]
}

usage() {
    cat <<'EOF'
Usage: kalighost [global-options] [command] [target] [command-args]
       ./kalighost.sh [global-options] [command] [target] [command-args]

KaliGhost orchestrator (Kali 'kalighost' & Arch/BlackArch 'ghostrider' macvlan
+ nftables Wi-Fi L2 MAC-NAT + Isolated VPN).

Global options:
  -t, --target <name>  Select profile/container: kalighost (kali) or ghostrider (arch).
  --profile <name>     Alias for --target.
  --all                Target all installed/running containers (stop, restart, renew, uninstall).
  --aur-helper <h>     AUR helper for Arch setup: yay, paru, or none (default: yay).
  --dry-run            Preview detected state and planned actions without modifying anything.
  --yes, -y            Accept defaults and skip interactive confirmations where safe.
  --verbose, -v        Show detailed diagnostic logs (e.g. during start/restart).
  --no-color           Disable ANSI colors (also honored via NO_COLOR env var or non-TTY).
  -h, --help           Show this help message.

Commands:
  setup            Blocking preflight with optional auto-repair, persistent install to
                   ~/.local/bin/kalighost & ~/.local/share/kalighost, distro selector
                   (Kali -> kalighost, Arch + BlackArch -> ghostrider), AUR helper choice,
                   config persistence (~/.config/kalighost/{env,profiles/*.env}), init,
                   password setup via chpasswd, and optional NM dispatcher / shell rc.
                   (Default if omitted)
  start            Start container, ensure wifi_bridge, acquire DHCP lease, open Kitty.
                   Auto-selects when 1 container exists; prompts when both coexist.
  stop             Stop dhcp watcher & container, remove container MAC from wifi_bridge.
  restart          Cleanly stop and start the container, re-acquiring DHCP and opening Kitty.
  renew            Renew DHCP lease inside running container without opening another Kitty.
  usb              Detect and interactively pass host Wi-Fi USB, serial (Arduino/ESP32),
                   Bluetooth, and USB devices into a running container (or detach them).
  status           Detailed diagnostic table of config, install, all containers, VPN,
                   watcher, host interface, nftables wifi_bridge, and NM dispatchers.
  prune-macs       Remove stale/orphan MAC entries from table netdev wifi_bridge.
  uninstall        Stop and remove selected container(s) cleanly (preserves shared network
                   and wifi_bridge while a sibling container or VM remains active).
EOF
}

# ------------------------------------------------------------------------------
# Multi-profile config loading, discovery & saving (~/.config/kalighost/)
# ------------------------------------------------------------------------------
normalize_target_alias() {
    local raw="$1"
    case "$raw" in
        kali|kalighost)             printf 'kalighost\n' ;;
        arch|blackarch|ghostrider)  printf 'ghostrider\n' ;;
        *)                          printf '%s\n' "$raw" ;;
    esac
}

profile_file_for() {
    printf '%s/%s.env\n' "$PROFILES_DIR" "$1"
}

distro_display_name() {
    local distro="${1:-kali}"
    local aur="${2:-none}"
    if [[ "$distro" == "arch" ]]; then
        printf 'Arch Linux + BlackArch (AUR: %s)\n' "${aur:-yay}"
    else
        printf 'Kali Linux (kali-rolling)\n'
    fi
}

_read_env_key() {
    local cfg="$1"
    local wanted="$2"
    [[ -r "$cfg" ]] || return 1
    local line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        if [[ "$key" == "$wanted" ]]; then
            val="${line#*=}"
            val="${val#\"}"
            val="${val%\"}"
            val="${val#\'}"
            val="${val%\'}"
            printf '%s\n' "$val"
            return 0
        fi
    done < "$cfg"
    return 1
}

load_global_config() {
    PENTEST_NETWORK=""
    PARENT_IFACE=""

    if [[ -r "$CONFIG_FILE" ]]; then
        local val
        if val="$(_read_env_key "$CONFIG_FILE" PENTEST_NETWORK)"; then
            PENTEST_NETWORK="$val"
        fi
        if val="$(_read_env_key "$CONFIG_FILE" PARENT_IFACE)"; then
            PARENT_IFACE="$val"
        fi
    fi

    [[ -n "$_CLI_PENTEST_NETWORK" ]] && PENTEST_NETWORK="$_CLI_PENTEST_NETWORK"
    [[ -n "$_CLI_PARENT_IFACE" ]] && PARENT_IFACE="$_CLI_PARENT_IFACE"

    PENTEST_NETWORK="${PENTEST_NETWORK:-kalighost-macvlan}"
    PARENT_IFACE="${PARENT_IFACE:-}"
}

_load_profile_file_vars() {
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
            BASE_DISTRO)       BASE_DISTRO="$val" ;;
            AUR_HELPER)        AUR_HELPER="$val" ;;
            PENTEST_USER)      PENTEST_USER="$val" ;;
            USER_SHELL)        USER_SHELL="$val" ;;
            PENTEST_CONTAINER) PENTEST_CONTAINER="$val" ;;
            PENTEST_HOSTNAME)  PENTEST_HOSTNAME="$val" ;;
            PENTEST_IMAGE)     PENTEST_IMAGE="$val" ;;
            WORKSPACE_DIR)     WORKSPACE_DIR="$val" ;;
        esac
    done < "$cfg"
}

_legacy_flat_profile_name() {
    [[ -r "$CONFIG_FILE" ]] || return 1
    local cname=""
    if cname="$(_read_env_key "$CONFIG_FILE" PENTEST_CONTAINER)" && [[ -n "$cname" ]]; then
        normalize_target_alias "$cname"
        return 0
    fi
    # Fallback: legacy file with profile keys (e.g. PENTEST_USER/WORKSPACE_DIR) but no PENTEST_CONTAINER
    if _read_env_key "$CONFIG_FILE" PENTEST_USER >/dev/null 2>&1 \
       || _read_env_key "$CONFIG_FILE" PENTEST_IMAGE >/dev/null 2>&1 \
       || _read_env_key "$CONFIG_FILE" WORKSPACE_DIR >/dev/null 2>&1; then
        printf 'kalighost\n'
        return 0
    fi
    return 1
}

_migrate_legacy_flat_profile_if_needed() {
    local saving_profile="$1"
    local legacy_p=""
    legacy_p="$(_legacy_flat_profile_name)" || return 0
    [[ "$legacy_p" == "$saving_profile" ]] && return 0

    local legacy_file
    legacy_file="$(profile_file_for "$legacy_p")"
    [[ -f "$legacy_file" ]] && return 0

    local l_distro l_aur l_user l_shell l_cont l_host l_img l_ws
    l_distro="$(_read_env_key "$CONFIG_FILE" BASE_DISTRO 2>/dev/null || printf 'kali')"
    l_aur="$(_read_env_key "$CONFIG_FILE" AUR_HELPER 2>/dev/null || printf 'none')"
    l_user="$(_read_env_key "$CONFIG_FILE" PENTEST_USER 2>/dev/null || printf 'user')"
    l_shell="$(_read_env_key "$CONFIG_FILE" USER_SHELL 2>/dev/null || printf '/bin/zsh')"
    l_cont="$(_read_env_key "$CONFIG_FILE" PENTEST_CONTAINER 2>/dev/null || printf '%s' "$legacy_p")"
    l_host="$(_read_env_key "$CONFIG_FILE" PENTEST_HOSTNAME 2>/dev/null || printf '%s' "$l_cont")"
    l_img="$(_read_env_key "$CONFIG_FILE" PENTEST_IMAGE 2>/dev/null || printf '%s' "$legacy_p")"
    l_ws="$(_read_env_key "$CONFIG_FILE" WORKSPACE_DIR 2>/dev/null || true)"

    mkdir -p "$PROFILES_DIR"
    chmod 0700 "$PROFILES_DIR"
    (
        umask 077
        cat > "$legacy_file" <<EOF
# KaliGhost profile '${legacy_p}' (migrated from legacy ${CONFIG_FILE})
# Passwords are NEVER stored in this file.
BASE_DISTRO="${l_distro}"
AUR_HELPER="${l_aur}"
PENTEST_USER="${l_user}"
USER_SHELL="${l_shell}"
PENTEST_CONTAINER="${l_cont}"
PENTEST_HOSTNAME="${l_host}"
PENTEST_IMAGE="${l_img}"
WORKSPACE_DIR="${l_ws}"
EOF
    )
    chmod 0600 "$legacy_file"
    tag_ok "Migrated legacy profile '${legacy_p}' to ${legacy_file} (0600)"
}

load_profile_config() {
    local profile
    profile="$(normalize_target_alias "${1:-kalighost}")"
    ACTIVE_PROFILE="$profile"
    ACTIVE_PROFILE_FILE="$(profile_file_for "$profile")"

    BASE_DISTRO=""
    AUR_HELPER=""
    PENTEST_USER=""
    USER_SHELL=""
    PENTEST_CONTAINER=""
    PENTEST_HOSTNAME=""
    PENTEST_IMAGE=""
    WORKSPACE_DIR=""

    local legacy_p=""
    legacy_p="$(_legacy_flat_profile_name 2>/dev/null || true)"

    if [[ -r "$ACTIVE_PROFILE_FILE" ]]; then
        _load_profile_file_vars "$ACTIVE_PROFILE_FILE"
    elif [[ -n "$legacy_p" && "$legacy_p" == "$profile" && -r "$CONFIG_FILE" ]]; then
        # Backward compatibility: inherit legacy flat ~/.config/kalighost/env
        _load_profile_file_vars "$CONFIG_FILE"
    fi

    # Infer distro from existing Docker container/image labels when no profile file exists yet
    if [[ -z "$BASE_DISTRO" ]] && command -v docker >/dev/null 2>&1; then
        local c_inspect="${PENTEST_CONTAINER:-$profile}"
        local lbl_distro=""
        lbl_distro="$(docker inspect -f '{{index .Config.Labels "org.kalighost.distro"}}' "$c_inspect" 2>/dev/null || true)"
        [[ -n "$lbl_distro" ]] && BASE_DISTRO="$lbl_distro"
    fi

    if [[ -z "$BASE_DISTRO" ]]; then
        if [[ "$profile" == "ghostrider" ]]; then
            BASE_DISTRO="arch"
        else
            BASE_DISTRO="kali"
        fi
    fi

    [[ -n "$_CLI_BASE_DISTRO" ]] && BASE_DISTRO="$_CLI_BASE_DISTRO"
    if [[ -n "$CLI_AUR_HELPER" ]]; then
        AUR_HELPER="$CLI_AUR_HELPER"
    elif [[ -n "$_CLI_AUR_HELPER" ]]; then
        AUR_HELPER="$_CLI_AUR_HELPER"
    fi

    [[ -n "$_CLI_PENTEST_USER" ]] && PENTEST_USER="$_CLI_PENTEST_USER"
    [[ -n "$_CLI_USER_SHELL" ]] && USER_SHELL="$_CLI_USER_SHELL"
    [[ -n "$_CLI_PENTEST_CONTAINER" ]] && PENTEST_CONTAINER="$_CLI_PENTEST_CONTAINER"
    [[ -n "$_CLI_PENTEST_HOSTNAME" ]] && PENTEST_HOSTNAME="$_CLI_PENTEST_HOSTNAME"
    [[ -n "$_CLI_PENTEST_IMAGE" ]] && PENTEST_IMAGE="$_CLI_PENTEST_IMAGE"
    [[ "$_CLI_WORKSPACE_DIR_SET" -eq 1 ]] && WORKSPACE_DIR="$_CLI_WORKSPACE_DIR"

    if [[ "$BASE_DISTRO" == "arch" ]]; then
        AUR_HELPER="${AUR_HELPER:-yay}"
        case "$AUR_HELPER" in
            yay|paru|none) ;;
            *) die "Unsupported AUR_HELPER '${AUR_HELPER}' (expected: yay, paru, or none)." ;;
        esac
    else
        BASE_DISTRO="kali"
        AUR_HELPER="none"
    fi

    PENTEST_USER="${PENTEST_USER:-user}"
    USER_SHELL="${USER_SHELL:-/bin/zsh}"
    PENTEST_CONTAINER="${PENTEST_CONTAINER:-${profile}}"
    PENTEST_HOSTNAME="${PENTEST_HOSTNAME:-${PENTEST_CONTAINER}}"
    PENTEST_IMAGE="${PENTEST_IMAGE:-${profile}}"
    WORKSPACE_DIR="${WORKSPACE_DIR-}"
}

load_config() {
    load_global_config
    local default_profile="kalighost"
    if [[ -n "$TARGET_SELECTOR" ]]; then
        default_profile="$(normalize_target_alias "$TARGET_SELECTOR")"
    elif [[ "$_CLI_BASE_DISTRO" == "arch" ]]; then
        default_profile="ghostrider"
    elif [[ -n "$_CLI_PENTEST_CONTAINER" ]]; then
        default_profile="$(normalize_target_alias "$_CLI_PENTEST_CONTAINER")"
    fi
    load_profile_config "$default_profile"
}

discover_managed_profiles() {
    local -a raw_profiles=()
    local f base cname

    if [[ -d "$PROFILES_DIR" ]]; then
        for f in "${PROFILES_DIR}"/*.env; do
            [[ -r "$f" ]] || continue
            base="$(basename "$f" .env)"
            [[ -n "$base" ]] && raw_profiles+=("$base")
        done
    fi

    # Legacy flat config counts as kalighost (or its configured container) if present
    if [[ -r "$CONFIG_FILE" ]]; then
        if cname="$(_read_env_key "$CONFIG_FILE" PENTEST_CONTAINER)" && [[ -n "$cname" ]]; then
            raw_profiles+=("$(normalize_target_alias "$cname")")
        fi
    fi

    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        for cname in kalighost ghostrider; do
            if docker container inspect "$cname" >/dev/null 2>&1; then
                raw_profiles+=("$cname")
            fi
        done
        while IFS= read -r cname; do
            [[ -n "$cname" ]] && raw_profiles+=("$cname")
        done < <(docker ps -a --filter "label=org.kalighost.managed=true" --format '{{.Names}}' 2>/dev/null || true)
    fi

    # Deduplicate with canonical ordering: kalighost first, ghostrider second, then others sorted
    local -a ordered=()
    local p seen
    for p in kalighost ghostrider; do
        for seen in "${raw_profiles[@]+"${raw_profiles[@]}"}"; do
            if [[ "$seen" == "$p" ]]; then
                ordered+=("$p")
                break
            fi
        done
    done

    local extra
    while IFS= read -r extra; do
        [[ -z "$extra" || "$extra" == "kalighost" || "$extra" == "ghostrider" ]] && continue
        ordered+=("$extra")
    done < <(printf '%s\n' "${raw_profiles[@]+"${raw_profiles[@]}"}" | sed '/^$/d' | sort -u)

    if (( ${#ordered[@]} > 0 )); then
        printf '%s\n' "${ordered[@]}"
    fi
}

discover_existing_profiles() {
    command -v docker >/dev/null 2>&1 || return 0
    docker info >/dev/null 2>&1 || return 0
    local p cname legacy_p=""
    legacy_p="$(_legacy_flat_profile_name 2>/dev/null || true)"
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        cname=""
        if [[ -r "$(profile_file_for "$p")" ]]; then
            cname="$(_read_env_key "$(profile_file_for "$p")" PENTEST_CONTAINER 2>/dev/null || true)"
        elif [[ -n "$legacy_p" && "$legacy_p" == "$p" && -r "$CONFIG_FILE" ]]; then
            cname="$(_read_env_key "$CONFIG_FILE" PENTEST_CONTAINER 2>/dev/null || true)"
        fi
        cname="${cname:-$p}"
        if docker container inspect "$cname" >/dev/null 2>&1; then
            printf '%s\n' "$p"
        fi
    done < <(discover_managed_profiles)
}

profile_container_name() {
    local p="$1"
    local cname="" legacy_p=""
    legacy_p="$(_legacy_flat_profile_name 2>/dev/null || true)"
    if [[ -r "$(profile_file_for "$p")" ]]; then
        cname="$(_read_env_key "$(profile_file_for "$p")" PENTEST_CONTAINER 2>/dev/null || true)"
    elif [[ -n "$legacy_p" && "$legacy_p" == "$p" && -r "$CONFIG_FILE" ]]; then
        cname="$(_read_env_key "$CONFIG_FILE" PENTEST_CONTAINER 2>/dev/null || true)"
    fi
    printf '%s\n' "${cname:-$p}"
}

profile_distro_name() {
    local p="$1"
    local d=""
    if [[ -r "$(profile_file_for "$p")" ]]; then
        d="$(_read_env_key "$(profile_file_for "$p")" BASE_DISTRO 2>/dev/null || true)"
    fi
    if [[ -z "$d" ]] && command -v docker >/dev/null 2>&1; then
        local cname
        cname="$(profile_container_name "$p")"
        d="$(docker inspect -f '{{index .Config.Labels "org.kalighost.distro"}}' "$cname" 2>/dev/null || true)"
    fi
    if [[ -z "$d" ]]; then
        [[ "$p" == "ghostrider" ]] && d="arch" || d="kali"
    fi
    printf '%s\n' "$d"
}

profile_running_state() {
    local cname
    cname="$(profile_container_name "$1")"
    if ! command -v docker >/dev/null 2>&1 || ! docker container inspect "$cname" >/dev/null 2>&1; then
        printf 'not created\n'
    elif [[ "$(docker inspect -f '{{.State.Running}}' "$cname" 2>/dev/null || printf 'false')" == "true" ]]; then
        printf 'running\n'
    else
        printf 'stopped\n'
    fi
}

profile_menu_row() {
    local p="$1"
    local cname distro state dshort
    cname="$(profile_container_name "$p")"
    distro="$(profile_distro_name "$p")"
    state="$(profile_running_state "$p")"
    if [[ "$distro" == "arch" ]]; then
        dshort="Arch + BlackArch"
    else
        dshort="Kali Linux"
    fi
    printf '%-14s (%-16s · %s)\n' "$cname" "$dshort" "$state"
}

# Resolve target container profile(s) dynamically for container subcommands.
# Usage: resolve_targets <mode> <prompt>
#   mode: single_existing | multi_existing | multi_running | multi_stop | multi_uninstall
resolve_targets() {
    local mode="$1"
    local prompt="${2:-Select target container:}"
    RESOLVED_TARGETS=()

    local -a candidates=()
    local p st

    if [[ -n "$TARGET_SELECTOR" ]]; then
        local norm
        norm="$(normalize_target_alias "$TARGET_SELECTOR")"
        RESOLVED_TARGETS=("$norm")
        return 0
    fi

    if [[ "$mode" == "multi_uninstall" ]]; then
        while IFS= read -r p; do
            [[ -n "$p" ]] && candidates+=("$p")
        done < <(discover_managed_profiles)
    else
        while IFS= read -r p; do
            [[ -n "$p" ]] && candidates+=("$p")
        done < <(discover_existing_profiles)
    fi

    if [[ "$mode" == "multi_running" ]]; then
        local -a running_only=()
        for p in "${candidates[@]+"${candidates[@]}"}"; do
            st="$(profile_running_state "$p")"
            [[ "$st" == "running" ]] && running_only+=("$p")
        done
        candidates=("${running_only[@]+"${running_only[@]}"}")
    elif [[ "$mode" == "multi_stop" ]]; then
        local -a running_stop=()
        for p in "${candidates[@]+"${candidates[@]}"}"; do
            st="$(profile_running_state "$p")"
            [[ "$st" == "running" ]] && running_stop+=("$p")
        done
        if (( ${#running_stop[@]} == 1 )); then
            RESOLVED_TARGETS=("${running_stop[0]}")
            return 0
        elif (( ${#running_stop[@]} > 1 )); then
            candidates=("${running_stop[@]}")
        fi
    fi

    if [[ "$TARGET_ALL" -eq 1 ]]; then
        if [[ "$mode" == "single_existing" ]]; then
            die "--all is not supported for '${SUBCMD}'. Specify --target <kalighost|ghostrider>."
        fi
        if (( ${#candidates[@]} == 0 )); then
            if [[ "$mode" == "multi_uninstall" ]]; then
                return 0
            fi
            die "No matching containers found for --all."
        fi
        RESOLVED_TARGETS=("${candidates[@]}")
        return 0
    fi

    if (( ${#candidates[@]} == 0 )); then
        if [[ "$mode" == "multi_uninstall" ]]; then
            return 0
        elif [[ "$mode" == "multi_running" ]]; then
            die "No running KaliGhost containers found. Start one with 'kalighost start' (or 'pentest') first."
        else
            die "No KaliGhost containers found. Run 'kalighost setup' first."
        fi
    fi

    if (( ${#candidates[@]} == 1 )); then
        RESOLVED_TARGETS=("${candidates[0]}")
        return 0
    fi

    # 2 or more candidates
    if [[ "$ASSUME_YES" -eq 1 || ! -t 0 || ! -t 1 ]]; then
        local hint="--target <kalighost|ghostrider>"
        [[ "$mode" != "single_existing" ]] && hint="${hint} or --all"
        die "Multiple containers available (${candidates[*]}). Re-run with ${hint}."
    fi

    local -a rows=()
    for p in "${candidates[@]}"; do
        rows+=("$(profile_menu_row "$p")")
    done
    local has_all_opt=0
    if [[ "$mode" != "single_existing" ]]; then
        has_all_opt=1
        if [[ "$mode" == "multi_uninstall" ]]; then
            rows+=("All containers (full uninstall)")
        else
            rows+=("All containers (${candidates[*]})")
        fi
    fi

    if ! select_menu "$prompt" 0 "${rows[@]}"; then
        die "Selection cancelled by user."
    fi

    if [[ "$has_all_opt" -eq 1 && "$MENU_SELECTED_IDX" -eq "${#candidates[@]}" ]]; then
        RESOLVED_TARGETS=("${candidates[@]}")
    else
        RESOLVED_TARGETS=("${candidates[$MENU_SELECTED_IDX]}")
    fi
}

format_workspace_label() {
    if [[ -z "${WORKSPACE_DIR:-}" ]]; then
        printf 'disabled (ephemeral/isolated — nothing mounted from host)\n'
    else
        printf '%s -> /home/%s/workspace\n' "$WORKSPACE_DIR" "$PENTEST_USER"
    fi
}

save_config() {
    mkdir -p "$CONFIG_DIR" "$PROFILES_DIR"
    chmod 0700 "$CONFIG_DIR" "$PROFILES_DIR"

    local profile_name="${ACTIVE_PROFILE:-$(normalize_target_alias "$PENTEST_CONTAINER")}"
    _migrate_legacy_flat_profile_if_needed "$profile_name"

    local global_rendered
    global_rendered="$(cat <<EOF
# KaliGhost global host configuration (managed by kalighost.sh)
# Per-container profiles live in ${PROFILES_DIR}/<profile>.env
# Passwords are NEVER stored in config files.
PENTEST_NETWORK="${PENTEST_NETWORK}"
PARENT_IFACE="${PARENT_IFACE}"
EOF
)"

    if [[ -f "$CONFIG_FILE" ]] && [[ "$(cat "$CONFIG_FILE" 2>/dev/null || true)" == "$global_rendered" ]]; then
        chmod 0600 "$CONFIG_FILE"
        tag_ok "Global configuration ${CONFIG_FILE} already up to date (reusing)"
    else
        (
            umask 077
            printf '%s\n' "$global_rendered" > "$CONFIG_FILE"
        )
        chmod 0600 "$CONFIG_FILE"
        tag_ok "Saved global configuration to ${CONFIG_FILE} (0600)"
    fi

    local profile_file
    profile_file="$(profile_file_for "$profile_name")"
    ACTIVE_PROFILE="$profile_name"
    ACTIVE_PROFILE_FILE="$profile_file"

    local profile_rendered
    profile_rendered="$(cat <<EOF
# KaliGhost profile '${profile_name}' (managed by kalighost.sh)
# Passwords are NEVER stored in this file.
BASE_DISTRO="${BASE_DISTRO}"
AUR_HELPER="${AUR_HELPER}"
PENTEST_USER="${PENTEST_USER}"
USER_SHELL="${USER_SHELL}"
PENTEST_CONTAINER="${PENTEST_CONTAINER}"
PENTEST_HOSTNAME="${PENTEST_HOSTNAME}"
PENTEST_IMAGE="${PENTEST_IMAGE}"
WORKSPACE_DIR="${WORKSPACE_DIR}"
EOF
)"

    if [[ -f "$profile_file" ]] && [[ "$(cat "$profile_file" 2>/dev/null || true)" == "$profile_rendered" ]]; then
        chmod 0600 "$profile_file"
        tag_ok "Profile configuration ${profile_file} already up to date (reusing)"
    else
        (
            umask 077
            printf '%s\n' "$profile_rendered" > "$profile_file"
        )
        chmod 0600 "$profile_file"
        tag_ok "Saved profile configuration to ${profile_file} (0600)"
    fi
}

# ------------------------------------------------------------------------------
# Host & Distro Helpers
# ------------------------------------------------------------------------------
run_root() {
    if [[ "${EUID}" -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

detect_distro_family() {
    local os_release="${1:-/etc/os-release}"
    local id="" id_like="" line key val tok

    if [[ -r "$os_release" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ -z "$line" || "$line" == \#* ]] && continue
            [[ "$line" == *=* ]] || continue
            key="${line%%=*}"
            val="${line#*=}"
            val="${val#\"}"
            val="${val%\"}"
            val="${val#\'}"
            val="${val%\'}"
            val="$(printf '%s' "$val" | tr '[:upper:]' '[:lower:]')"
            case "$key" in
                ID)      id="$val" ;;
                ID_LIKE) id_like="$val" ;;
            esac
        done < "$os_release"
    fi

    local -a tokens=()
    read -r -a tokens <<< "${id} ${id_like}"
    for tok in ${tokens[@]+"${tokens[@]}"}; do
        case "$tok" in
            fedora|rhel|centos|rocky|almalinux)
                printf 'fedora\n'
                return 0
                ;;
            debian|ubuntu|linuxmint|pop|kali|raspbian)
                printf 'debian\n'
                return 0
                ;;
            arch|manjaro|endeavouros|cachyos|garuda|arcolinux)
                printf 'arch\n'
                return 0
                ;;
        esac
    done

    # Fallback by available package manager
    if command -v dnf >/dev/null 2>&1; then
        printf 'fedora\n'
    elif command -v apt-get >/dev/null 2>&1; then
        printf 'debian\n'
    elif command -v pacman >/dev/null 2>&1; then
        printf 'arch\n'
    else
        printf 'unknown\n'
    fi
}

detect_distro_name() {
    local os_release="${1:-/etc/os-release}"
    local pretty="" line val
    if [[ -r "$os_release" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" == PRETTY_NAME=* ]] || continue
            val="${line#*=}"
            val="${val#\"}"
            val="${val%\"}"
            val="${val#\'}"
            val="${val%\'}"
            pretty="$val"
            break
        done < "$os_release"
    fi
    printf '%s\n' "${pretty:-Linux}"
}

detect_pkg_manager() {
    local family="${1:-$(detect_distro_family)}"
    case "$family" in
        fedora)
            if command -v dnf >/dev/null 2>&1; then
                printf 'dnf\n'
                return 0
            fi
            ;;
        debian)
            if command -v apt-get >/dev/null 2>&1; then
                printf 'apt-get\n'
                return 0
            fi
            ;;
        arch)
            if command -v pacman >/dev/null 2>&1; then
                printf 'pacman\n'
                return 0
            fi
            ;;
    esac

    if command -v dnf >/dev/null 2>&1; then
        printf 'dnf\n'
    elif command -v apt-get >/dev/null 2>&1; then
        printf 'apt-get\n'
    elif command -v pacman >/dev/null 2>&1; then
        printf 'pacman\n'
    elif command -v zypper >/dev/null 2>&1; then
        printf 'zypper\n'
    elif command -v apk >/dev/null 2>&1; then
        printf 'apk\n'
    else
        printf 'unknown\n'
    fi
}

selinux_is_active() {
    command -v getenforce >/dev/null 2>&1 || return 1
    local mode
    mode="$(getenforce 2>/dev/null || printf 'Disabled')"
    [[ -n "$mode" && "$mode" != "Disabled" ]]
}

map_tool_to_pkg() {
    local mgr="$1"
    local tool="$2"
    case "$tool" in
        docker)
            case "$mgr" in
                dnf)     printf 'moby-engine docker-cli\n' ;;
                apt-get) printf 'docker.io\n' ;;
                pacman)  printf 'docker\n' ;;
                *)       printf 'docker\n' ;;
            esac
            ;;
        nft)
            printf 'nftables\n'
            ;;
        iw)
            printf 'iw\n'
            ;;
        ip)
            if [[ "$mgr" == "dnf" ]]; then
                printf 'iproute\n'
            else
                printf 'iproute2\n'
            fi
            ;;
        xhost)
            case "$mgr" in
                dnf)     printf 'xhost\n' ;;
                apt-get) printf 'x11-xserver-utils\n' ;;
                pacman)  printf 'xorg-xhost\n' ;;
                *)       printf 'xhost\n' ;;
            esac
            ;;
        lsusb)
            printf 'usbutils\n'
            ;;
        udevadm)
            case "$mgr" in
                dnf)     printf 'systemd-udev\n' ;;
                apt-get) printf 'udev\n' ;;
                pacman)  printf 'systemd\n' ;;
                *)       printf 'udev\n' ;;
            esac
            ;;
        nmcli)
            case "$mgr" in
                dnf)     printf 'NetworkManager\n' ;;
                apt-get) printf 'network-manager\n' ;;
                pacman)  printf 'networkmanager\n' ;;
                *)       printf 'networkmanager\n' ;;
            esac
            ;;
        python3)
            if [[ "$mgr" == "pacman" ]]; then
                printf 'python\n'
            else
                printf 'python3\n'
            fi
            ;;
        jq)
            printf 'jq\n'
            ;;
        awk)
            printf 'gawk\n'
            ;;
        grep)
            printf 'grep\n'
            ;;
        sed)
            printf 'sed\n'
            ;;
        *)
            printf '%s\n' "$tool"
            ;;
    esac
}

format_install_hint() {
    local mgr="$1"
    shift
    local pkgs="$*"
    case "$mgr" in
        dnf)     printf 'sudo dnf install -y %s\n' "$pkgs" ;;
        apt-get) printf 'sudo apt-get update && sudo apt-get install -y %s\n' "$pkgs" ;;
        pacman)  printf 'sudo pacman -S --needed --noconfirm %s\n' "$pkgs" ;;
        zypper)  printf 'sudo zypper install -y %s\n' "$pkgs" ;;
        apk)     printf 'sudo apk add %s\n' "$pkgs" ;;
        *)       printf 'Install required packages via your distro package manager: %s\n' "$pkgs" ;;
    esac
}

run_pkg_install() {
    local mgr="$1"
    shift
    case "$mgr" in
        dnf)     run_root dnf install -y "$@" ;;
        apt-get) run_root apt-get update && run_root apt-get install -y "$@" ;;
        pacman)  run_root pacman -S --needed --noconfirm "$@" ;;
        zypper)  run_root zypper install -y "$@" ;;
        apk)     run_root apk add "$@" ;;
        *)       return 1 ;;
    esac
}

is_wireless_iface() {
    local iface="$1"
    [[ -n "$iface" ]] || return 1
    [[ "$iface" == wl* || -d "/sys/class/net/${iface}/wireless" ]]
}

iface_type_label() {
    local iface="$1"
    if is_wireless_iface "$iface"; then
        printf 'Wi-Fi'
    else
        printf 'Ethernet'
    fi
}

iface_operstate() {
    local iface="$1"
    if [[ -r "/sys/class/net/${iface}/operstate" ]]; then
        tr '[:lower:]' '[:upper:]' < "/sys/class/net/${iface}/operstate"
    else
        printf 'UNKNOWN'
    fi
}

iface_ipv4() {
    local iface="$1"
    ip -4 -o addr show dev "$iface" scope global 2>/dev/null | awk '{print $4; exit}' || true
}

iface_mac() {
    local iface="$1"
    if [[ -r "/sys/class/net/${iface}/address" ]]; then
        tr '[:upper:]' '[:lower:]' < "/sys/class/net/${iface}/address"
    fi
}

detect_default_iface() {
    ip -4 route show default 2>/dev/null | awk '{print $5; exit}' || true
}

list_candidate_ifaces() {
    local iface
    while IFS= read -r iface; do
        [[ -z "$iface" ]] && continue
        case "$iface" in
            lo|docker*|br-*|veth*|virbr*|tun*|tap*|macvtap*|tailscale*|wg*)
                continue
                ;;
        esac
        printf '%s\n' "$iface"
    done < <(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | sed 's/@.*//' | sort -u)
}

expand_tilde() {
    local path="$1"
    if [[ "$path" == \~ ]]; then
        printf '%s\n' "$HOME"
    elif [[ "$path" == \~/* ]]; then
        printf '%s/%s\n' "$HOME" "${path#\~/}"
    else
        printf '%s\n' "$path"
    fi
}

# ------------------------------------------------------------------------------
# Gatekeeper Preflight with Optional Distro-Aware Auto-Repair
# ------------------------------------------------------------------------------
preflight_gatekeeper() {
    print_section "Preflight & Host Diagnostics"

    local distro_family distro_name pkg_mgr
    distro_family="$(detect_distro_family)"
    distro_name="$(detect_distro_name)"
    pkg_mgr="$(detect_pkg_manager "$distro_family")"
    tag_info "Distro detected          : ${distro_name} (family: ${distro_family})"
    tag_info "Package manager detected : ${pkg_mgr}"

    # 1. Base repairable tools (ip, awk, grep, sed) + nft (if wireless interface exists)
    local -a required_tools=(ip awk grep sed)
    local has_wireless=0
    local cand
    if command -v ip >/dev/null 2>&1; then
        while IFS= read -r cand; do
            if is_wireless_iface "$cand"; then
                has_wireless=1
                break
            fi
        done < <(list_candidate_ifaces)
    fi
    if [[ "$has_wireless" -eq 1 ]]; then
        required_tools+=(nft)
    fi

    local -a missing_tools=()
    local -a missing_pkgs=()
    local tool pkg_list pkg_word existing_pkg dup

    for tool in "${required_tools[@]}"; do
        if command -v "$tool" >/dev/null 2>&1; then
            if [[ "$tool" == "nft" ]]; then
                local nft_ver
                nft_ver="$(nft --version 2>/dev/null || printf 'installed')"
                tag_ok "Required tool 'nft' found (${nft_ver})"
            else
                tag_ok "Required tool '${tool}' found ($(command -v "$tool"))"
            fi
        else
            tag_err "Missing required tool: '${tool}'"
            missing_tools+=("$tool")
            pkg_list="$(map_tool_to_pkg "$pkg_mgr" "$tool")"
            local -a pkg_words=()
            read -r -a pkg_words <<< "$pkg_list"
            for pkg_word in ${pkg_words[@]+"${pkg_words[@]}"}; do
                dup=0
                if (( ${#missing_pkgs[@]} > 0 )); then
                    for existing_pkg in "${missing_pkgs[@]}"; do
                        [[ "$existing_pkg" == "$pkg_word" ]] && dup=1 && break
                    done
                fi
                [[ "$dup" -eq 0 ]] && missing_pkgs+=("$pkg_word")
            done
        fi
    done

    if [[ "${#missing_tools[@]}" -gt 0 ]]; then
        local install_hint
        install_hint="$(format_install_hint "$pkg_mgr" "${missing_pkgs[@]}")"
        tag_warn "Missing dependencies (${missing_tools[*]}) can be installed with:"
        printf '         %s%s%s\n' "$C_ACCENT" "$install_hint" "$C_RESET"

        if [[ "$DRY_RUN" -eq 1 ]]; then
            die "[DRY-RUN] Blocking preflight failure: install missing dependencies first (${install_hint})."
        fi

        if [[ "$pkg_mgr" != "unknown" ]] && confirm_menu "Attempt automatic installation (${missing_pkgs[*]}) via ${pkg_mgr}?" "Y"; then
            if ! run_pkg_install "$pkg_mgr" "${missing_pkgs[@]}"; then
                tag_err "Automatic installation failed."
                printf '         Run manually: %s%s%s\n' "$C_ACCENT" "$install_hint" "$C_RESET" >&2
                exit 1
            fi
            # Re-verify every missing tool after repair
            for tool in "${missing_tools[@]}"; do
                if ! command -v "$tool" >/dev/null 2>&1; then
                    tag_err "Tool '${tool}' is still missing after installation."
                    printf '         Run manually: %s%s%s\n' "$C_ACCENT" "$install_hint" "$C_RESET" >&2
                    exit 1
                fi
                tag_ok "Verified repaired tool '${tool}'"
            done
        else
            tag_err "Preflight aborted. Resolve with: ${install_hint}"
            exit 1
        fi
    fi

    # Check nftables >= 1.0 when nft is present
    if command -v nft >/dev/null 2>&1; then
        local nft_major
        nft_major="$(nft --version 2>/dev/null | sed -nE 's/.*v([0-9]+)\..*/\1/p' | head -n1 || true)"
        if [[ -n "$nft_major" && "$nft_major" -lt 1 ]]; then
            tag_err "nftables >= 1.0 is required for netdev egress hooks (found: $(nft --version 2>/dev/null))."
            tag_info "Upgrade nftables from your distro repositories before running setup."
            exit 1
        fi
    elif [[ "$has_wireless" -eq 0 ]]; then
        tag_warn "nftables ('nft') not installed (optional for wired Ethernet, required for Wi-Fi)"
    fi

    # 2. Docker CLI presence (never overwrite an existing working Docker CE / distro installation)
    if ! command -v docker >/dev/null 2>&1; then
        tag_err "Required tool 'docker' is MISSING."
        case "$pkg_mgr" in
            dnf)     tag_info "Install Docker: sudo dnf install -y moby-engine docker-cli && sudo systemctl enable --now docker && sudo usermod -aG docker \"\$USER\"" ;;
            apt-get) tag_info "Install Docker: sudo apt-get update && sudo apt-get install -y docker.io && sudo systemctl enable --now docker && sudo usermod -aG docker \"\$USER\" (or use Docker CE if preferred)" ;;
            pacman)  tag_info "Install Docker: sudo pacman -S --needed --noconfirm docker && sudo systemctl enable --now docker && sudo usermod -aG docker \"\$USER\"" ;;
            *)       tag_info "Install Docker Engine and add your user to the 'docker' group, then re-run ./kalighost.sh setup." ;;
        esac
        exit 1
    fi
    tag_ok "Required tool 'docker' found ($(command -v docker))"

    # 3. Docker daemon reachability (auto-repairable if docker.service is simply stopped)
    if ! run_with_spinner "Checking Docker daemon health" docker info; then
        if command -v systemctl >/dev/null 2>&1 && ! systemctl is-active --quiet docker.service 2>/dev/null; then
            tag_warn "Docker daemon (docker.service) appears to be stopped."
            if [[ "$DRY_RUN" -eq 1 ]]; then
                die "[DRY-RUN] Blocking preflight failure: start Docker with 'sudo systemctl start docker'."
            fi

            if confirm_menu "Start docker.service automatically (sudo systemctl start docker)?" "Y"; then
                if ! run_root systemctl start docker; then
                    tag_err "Failed to start docker.service."
                    tag_info "Inspect with: sudo systemctl status docker.service && journalctl -u docker.service -n 30"
                    exit 1
                fi
                sleep 1
                if ! run_with_spinner "Re-checking Docker daemon health" docker info; then
                    tag_err "docker.service started, but current user still cannot access Docker socket."
                    tag_info "Fix permissions with: sudo usermod -aG docker \"${USER:-$(id -un)}\" && newgrp docker"
                    exit 1
                fi
            else
                tag_err "Preflight aborted. Start Docker with: sudo systemctl start docker"
                exit 1
            fi
        else
            tag_err "Docker daemon is unreachable or current user lacks socket permissions."
            tag_info "Fix with: sudo usermod -aG docker \"${USER:-$(id -un)}\" && newgrp docker"
            exit 1
        fi
    else
        local dver
        dver="$(docker version --format '{{.Server.Version}}' 2>/dev/null || printf 'running')"
        tag_info "Docker Engine version    : ${dver}"
    fi

    # 4. Optional tools & bridgeqemu coexistence (non-blocking)
    local -a opt_check=(xhost iw lsusb udevadm nmcli python3 virsh)
    if selinux_is_active; then
        opt_check+=(restorecon)
    fi
    local -a opt_present=()
    local -a opt_missing=()
    local -a opt_hint_pkgs=()
    local opt_cmd
    for opt_cmd in "${opt_check[@]}"; do
        if command -v "$opt_cmd" >/dev/null 2>&1; then
            opt_present+=("$opt_cmd")
        else
            opt_missing+=("$opt_cmd")
            case "$opt_cmd" in
                xhost|iw|lsusb|udevadm|nmcli|python3)
                    pkg_list="$(map_tool_to_pkg "$pkg_mgr" "$opt_cmd")"
                    local -a opt_pkg_words=()
                    read -r -a opt_pkg_words <<< "$pkg_list"
                    for pkg_word in ${opt_pkg_words[@]+"${opt_pkg_words[@]}"}; do
                        dup=0
                        if (( ${#opt_hint_pkgs[@]} > 0 )); then
                            for existing_pkg in "${opt_hint_pkgs[@]}"; do
                                [[ "$existing_pkg" == "$pkg_word" ]] && dup=1 && break
                            done
                        fi
                        [[ "$dup" -eq 0 ]] && opt_hint_pkgs+=("$pkg_word")
                    done
                    ;;
            esac
        fi
    done
    [[ "${#opt_present[@]}" -gt 0 ]] && tag_info "Optional tools available : ${opt_present[*]}"
    [[ "${#opt_missing[@]}" -gt 0 ]] && tag_info "Optional tools absent    : ${opt_missing[*]}"
    if (( ${#opt_hint_pkgs[@]} > 0 )) && [[ "$pkg_mgr" != "unknown" ]]; then
        tag_info "Optional GUI/USB hint    : $(format_install_hint "$pkg_mgr" "${opt_hint_pkgs[@]}")"
    fi

    if [[ -f "$QEMU_DISPATCHER" ]]; then
        tag_ok "bridgeqemu detected (${QEMU_DISPATCHER}) — will remain untouched"
    else
        tag_info "bridgeqemu dispatcher not detected"
    fi

    if [[ -f "$KALIGHOST_DISPATCHER" ]]; then
        tag_ok "KaliGhost NM dispatcher installed (${KALIGHOST_DISPATCHER})"
    else
        tag_info "KaliGhost NM dispatcher not installed yet"
    fi

    if [[ -f "$LEGACY_DISPATCHER" ]]; then
        tag_warn "Legacy NM dispatcher detected (${LEGACY_DISPATCHER}) — will be replaced/cleaned during setup or uninstall"
    fi
    if [[ -d "$LEGACY_CONFIG_DIR" ]]; then
        tag_warn "Legacy config directory detected (${LEGACY_CONFIG_DIR}) — active config is ${CONFIG_FILE}"
    fi
    if [[ "$PENTEST_CONTAINER" != "$LEGACY_CONTAINER_NAME" ]] && docker container inspect "$LEGACY_CONTAINER_NAME" >/dev/null 2>&1; then
        tag_warn "Legacy container '${LEGACY_CONTAINER_NAME}' detected — clean it up via 'kalighost uninstall' or 'docker rm -f ${LEGACY_CONTAINER_NAME}'"
    fi
}

# ------------------------------------------------------------------------------
# Interface Selection (all physical candidates, default first & preselected)
# ------------------------------------------------------------------------------
select_parent_interface() {
    print_section "Network Interface Selection"

    local default_route_iface
    default_route_iface="$(detect_default_iface)"
    local preferred_iface="${PARENT_IFACE:-$default_route_iface}"

    local -a ordered_ifaces=()
    local -a up_ifaces=()
    local -a down_ifaces=()
    local cand state

    while IFS= read -r cand; do
        [[ -z "$cand" ]] && continue
        if [[ "$cand" == "$preferred_iface" ]]; then
            ordered_ifaces=("$cand" "${ordered_ifaces[@]}")
            continue
        fi
        state="$(iface_operstate "$cand")"
        if [[ "$state" == "UP" ]]; then
            up_ifaces+=("$cand")
        else
            down_ifaces+=("$cand")
        fi
    done < <(list_candidate_ifaces)

    ordered_ifaces+=("${up_ifaces[@]}" "${down_ifaces[@]}")

    if [[ "${#ordered_ifaces[@]}" -eq 0 ]]; then
        die "No physical Wi-Fi or Ethernet interfaces detected on this host."
    fi

    local -a menu_rows=()
    local iface itype istate iip imac badge row
    for iface in "${ordered_ifaces[@]}"; do
        itype="$(iface_type_label "$iface")"
        istate="$(iface_operstate "$iface")"
        iip="$(iface_ipv4 "$iface")"
        imac="$(iface_mac "$iface")"
        badge=""
        if [[ "$iface" == "$default_route_iface" ]]; then
            badge="  ★ default"
        fi
        row="$(printf '%-12s %-9s %-5s %-18s %s%s' \
            "$iface" "$itype" "$istate" "${iip:-no IP}" "${imac:-unknown}" "$badge")"
        menu_rows+=("$row")
    done

    if [[ "$DRY_RUN" -eq 1 || "$ASSUME_YES" -eq 1 || ! -t 0 || ! -t 1 ]]; then
        tag_info "Detected physical interfaces (default preselected):"
        local r
        for r in "${menu_rows[@]}"; do
            printf '    %s%s%s\n' "$C_MUTED" "$r" "$C_RESET"
        done
        PARENT_IFACE="${ordered_ifaces[0]}"
        tag_ok "Selected parent interface: ${PARENT_IFACE} ($(iface_type_label "$PARENT_IFACE"))"
        return 0
    fi

    if ! select_menu "Select parent network interface:" 0 "${menu_rows[@]}"; then
        die "Interface selection cancelled by user."
    fi

    PARENT_IFACE="${ordered_ifaces[$MENU_SELECTED_IDX]}"
    tag_ok "Selected parent interface: ${PARENT_IFACE} ($(iface_type_label "$PARENT_IFACE"))"
}

# ------------------------------------------------------------------------------
# Profile / Distro Selection & Customization Wizard
# ------------------------------------------------------------------------------
select_setup_profile() {
    print_section "Base Distribution Profile"

    if [[ -n "$TARGET_SELECTOR" ]]; then
        load_profile_config "$TARGET_SELECTOR"
        tag_ok "Selected profile: ${ACTIVE_PROFILE} ($(distro_display_name "$BASE_DISTRO" "$AUR_HELPER"))"
        return 0
    fi

    if [[ -n "$_CLI_BASE_DISTRO" ]]; then
        local from_env="kalighost"
        [[ "$_CLI_BASE_DISTRO" == "arch" ]] && from_env="ghostrider"
        load_profile_config "$from_env"
        tag_ok "Selected profile from BASE_DISTRO: ${ACTIVE_PROFILE} ($(distro_display_name "$BASE_DISTRO" "$AUR_HELPER"))"
        return 0
    fi

    if [[ "$DRY_RUN" -eq 1 || "$ASSUME_YES" -eq 1 || ! -t 0 || ! -t 1 ]]; then
        load_profile_config "kalighost"
        tag_info "Non-interactive / dry-run mode: using profile '${ACTIVE_PROFILE}' ($(distro_display_name "$BASE_DISTRO" "$AUR_HELPER"))."
        return 0
    fi

    local kali_badge="new" arch_badge="new"
    local kali_state arch_state
    kali_state="$(profile_running_state kalighost)"
    arch_state="$(profile_running_state ghostrider)"
    [[ "$kali_state" != "not created" ]] && kali_badge="installed · ${kali_state}"
    [[ "$arch_state" != "not created" ]] && arch_badge="installed · ${arch_state}"

    if ! select_menu "Select base distribution to install or configure:" 0 \
        "Kali Linux            -> container 'kalighost'   [${kali_badge}]" \
        "Arch Linux + BlackArch -> container 'ghostrider' [${arch_badge}]"; then
        die "Setup cancelled by user."
    fi

    if [[ "$MENU_SELECTED_IDX" -eq 0 ]]; then
        load_profile_config "kalighost"
    else
        load_profile_config "ghostrider"
    fi
    tag_ok "Selected profile: ${ACTIVE_PROFILE} ($(distro_display_name "$BASE_DISTRO" "$AUR_HELPER"))"
}

run_wizard() {
    print_section "Customization (${ACTIVE_PROFILE} · $(distro_display_name "$BASE_DISTRO" "$AUR_HELPER"))"

    REBUILD_IMAGE=0
    USER_PASSWORD=""

    local image_exists=0
    if docker image inspect "$PENTEST_IMAGE" >/dev/null 2>&1; then
        image_exists=1
    fi

    if [[ "$DRY_RUN" -eq 1 || "$ASSUME_YES" -eq 1 || ! -t 0 || ! -t 1 ]]; then
        tag_info "Non-interactive / dry-run mode: using current config/defaults."
        return 0
    fi

    local input=""

    if [[ "$BASE_DISTRO" == "arch" ]]; then
        local aur_default_idx=0
        case "$AUR_HELPER" in
            yay)  aur_default_idx=0 ;;
            paru) aur_default_idx=1 ;;
            none) aur_default_idx=2 ;;
        esac
        if ! select_menu "Select AUR helper for Arch Linux (${PENTEST_CONTAINER}):" "$aur_default_idx" \
            "yay   (yay-bin  — recommended, pacman-like syntax)" \
            "paru  (paru-bin — Rust-based, stricter PKGBUILD review)" \
            "none  (skip AUR helper — official Arch + BlackArch repos only)"; then
            die "Setup cancelled by user."
        fi
        case "$MENU_SELECTED_IDX" in
            0) AUR_HELPER="yay" ;;
            1) AUR_HELPER="paru" ;;
            2) AUR_HELPER="none" ;;
        esac
        tag_ok "Selected AUR helper: ${AUR_HELPER}"
        printf '\n'
    fi

    printf '  %s[?]%s Container username %s[%s]%s: ' "${C_BOLD}${C_ACCENT}" "$C_RESET" "$C_SLATE" "$PENTEST_USER" "$C_RESET"
    read -r input || true
    [[ -n "$input" ]] && PENTEST_USER="$input"

    local shell_default_idx=0
    [[ "$USER_SHELL" == "/bin/bash" ]] && shell_default_idx=1
    printf '\n'
    if ! select_menu "Select container login shell:" "$shell_default_idx" "/bin/zsh   (recommended)" "/bin/bash"; then
        die "Setup cancelled by user."
    fi
    if [[ "$MENU_SELECTED_IDX" -eq 0 ]]; then
        USER_SHELL="/bin/zsh"
    else
        USER_SHELL="/bin/bash"
    fi
    tag_ok "Selected shell: ${USER_SHELL}"
    printf '\n'

    local prev_container="$PENTEST_CONTAINER"
    printf '  %s[?]%s Container name %s[%s]%s: ' "${C_BOLD}${C_ACCENT}" "$C_RESET" "$C_SLATE" "$PENTEST_CONTAINER" "$C_RESET"
    read -r input || true
    if [[ -n "$input" ]]; then
        PENTEST_CONTAINER="$input"
        if [[ "$PENTEST_HOSTNAME" == "$prev_container" ]]; then
            PENTEST_HOSTNAME="$PENTEST_CONTAINER"
        fi
    fi

    printf '  %s[?]%s Container hostname %s[%s]%s: ' "${C_BOLD}${C_ACCENT}" "$C_RESET" "$C_SLATE" "$PENTEST_HOSTNAME" "$C_RESET"
    read -r input || true
    [[ -n "$input" ]] && PENTEST_HOSTNAME="$input"

    local ws_default_idx=0
    [[ -n "$WORKSPACE_DIR" ]] && ws_default_idx=1
    printf '\n'
    if ! select_menu "Workspace storage mode:" "$ws_default_idx" \
        "Isolated / Ephemeral — no host bind mount (recommended)" \
        "Persistent workspace — bind mount host directory"; then
        die "Setup cancelled by user."
    fi

    if [[ "$MENU_SELECTED_IDX" -eq 0 ]]; then
        WORKSPACE_DIR=""
        tag_ok "Workspace dir: $(format_workspace_label)"
    else
        local default_ws="${WORKSPACE_DIR:-${HOME}/pentest-workspace}"
        printf '\n'
        printf '  %s[?]%s Persistent workspace directory %s[%s]%s: ' \
            "${C_BOLD}${C_ACCENT}" "$C_RESET" "$C_SLATE" "$default_ws" "$C_RESET"
        read -r input || true
        if [[ -n "$input" ]]; then
            WORKSPACE_DIR="$(expand_tilde "$input")"
        else
            WORKSPACE_DIR="$(expand_tilde "$default_ws")"
        fi
        tag_ok "Workspace dir: $(format_workspace_label)"
    fi

    if [[ "$image_exists" -eq 1 ]]; then
        local existing_distro existing_aur
        existing_distro="$(docker image inspect -f '{{index .Config.Labels "org.kalighost.distro"}}' "$PENTEST_IMAGE" 2>/dev/null || true)"
        existing_aur="$(docker image inspect -f '{{index .Config.Labels "org.kalighost.aur_helper"}}' "$PENTEST_IMAGE" 2>/dev/null || true)"
        [[ -z "$existing_distro" ]] && existing_distro="kali"
        [[ -z "$existing_aur" ]] && existing_aur="none"

        printf '\n'
        if [[ "$existing_distro" != "$BASE_DISTRO" ]] || [[ "$BASE_DISTRO" == "arch" && "$existing_aur" != "$AUR_HELPER" ]]; then
            tag_warn "Existing image '${PENTEST_IMAGE}' (${existing_distro}/${existing_aur}) differs from requested (${BASE_DISTRO}/${AUR_HELPER}); scheduling rebuild."
            REBUILD_IMAGE=1
        else
            tag_info "Docker image '${PENTEST_IMAGE}' already exists (reused by default)."
            if confirm_menu "Rebuild Docker image '${PENTEST_IMAGE}'?" "N"; then
                REBUILD_IMAGE=1
            fi
        fi
    fi

    # Password prompt — NEVER persisted to ~/.config/kalighost/env or --build-arg
    printf '\n'
    local pw1="" pw2=""
    local container_exists=0
    docker container inspect "$PENTEST_CONTAINER" >/dev/null 2>&1 && container_exists=1

    while true; do
        if [[ "$container_exists" -eq 1 ]]; then
            printf '  %s[?]%s Password for %s (leave empty to keep existing): ' "${C_BOLD}${C_ACCENT}" "$C_RESET" "$PENTEST_USER"
        else
            printf '  %s[?]%s Password for %s (applied via chpasswd, never saved): ' "${C_BOLD}${C_ACCENT}" "$C_RESET" "$PENTEST_USER"
        fi
        read -rs pw1 || true
        printf '\n'

        if [[ -z "$pw1" ]]; then
            if [[ "$container_exists" -eq 1 ]]; then
                tag_info "Keeping existing password inside ${PENTEST_CONTAINER}."
                break
            fi
            tag_warn "Password cannot be empty for a new container."
            continue
        fi

        printf '  %s[?]%s Confirm password: ' "${C_BOLD}${C_ACCENT}" "$C_RESET"
        read -rs pw2 || true
        printf '\n'

        if [[ "$pw1" == "$pw2" ]]; then
            USER_PASSWORD="$pw1"
            tag_ok "Password captured in memory (will be applied via chpasswd and cleared)."
            break
        fi
        tag_warn "Passwords do not match. Try again."
    done
    unset pw1 pw2
}

apply_container_password_and_shell() {
    local was_running=0
    if [[ "$(docker inspect -f '{{.State.Running}}' "$PENTEST_CONTAINER")" == "true" ]]; then
        was_running=1
    else
        run_with_spinner "Starting ${PENTEST_CONTAINER} briefly to apply credentials" docker start "$PENTEST_CONTAINER"
    fi

    if ! docker exec -u root "$PENTEST_CONTAINER" id "$PENTEST_USER" >/dev/null 2>&1; then
        tag_warn "User '${PENTEST_USER}' does not exist in reused image '${PENTEST_IMAGE}' (rebuild image with --build to bake a new username)."
    else
        if [[ -n "$USER_PASSWORD" ]]; then
            printf '%s:%s\n' "$PENTEST_USER" "$USER_PASSWORD" | docker exec -i -u root "$PENTEST_CONTAINER" chpasswd
            tag_ok "Updated password for '${PENTEST_USER}' inside ${PENTEST_CONTAINER} via chpasswd."
        fi
        if docker exec -u root "$PENTEST_CONTAINER" test -x "$USER_SHELL" >/dev/null 2>&1; then
            docker exec -u root "$PENTEST_CONTAINER" chsh -s "$USER_SHELL" "$PENTEST_USER" >/dev/null 2>&1 || true
        fi
    fi

    unset USER_PASSWORD

    if [[ "$was_running" -eq 0 ]]; then
        run_with_spinner "Stopping ${PENTEST_CONTAINER} after credential setup" docker stop "$PENTEST_CONTAINER"
    fi
}

host_shell_installed() {
    local sh_name="$1"
    if command -v "$sh_name" >/dev/null 2>&1; then
        return 0
    fi
    if [[ -r /etc/shells ]] && grep -Eq "/${sh_name}\$" /etc/shells 2>/dev/null; then
        return 0
    fi
    return 1
}

shell_target_file() {
    local sh_name="$1"
    case "$sh_name" in
        bash) printf '%s/.bashrc\n' "$HOME" ;;
        zsh)  printf '%s/.zshrc\n' "$HOME" ;;
        fish) printf '%s/.config/fish/conf.d/kalighost.fish\n' "$HOME" ;;
        dash)
            if [[ -n "${ENV:-}" ]]; then
                printf '%s\n' "$ENV"
            else
                printf '%s/.profile\n' "$HOME"
            fi
            ;;
        ksh)  printf '%s/.kshrc\n' "$HOME" ;;
    esac
}

check_local_bin_path() {
    case ":${PATH}:" in
        *":${LOCAL_BIN_DIR}:"*)
            tag_ok "${LOCAL_BIN_DIR} is in PATH ('kalighost' available globally)"
            ;;
        *)
            tag_warn "${LOCAL_BIN_DIR} is NOT in your PATH."
            tag_info "Add it to your shell profile: export PATH=\"${LOCAL_BIN_DIR}:\$PATH\""
            ;;
    esac
}

install_file_if_changed() {
    local src="$1"
    local dst="$2"
    local mode="$3"

    [[ -f "$src" ]] || return 1
    if [[ -f "$dst" ]] && cmp -s "$src" "$dst" && [[ "$(stat -c '%a' "$dst" 2>/dev/null || true)" == "$mode" ]]; then
        return 1
    fi
    install -m "$mode" "$src" "$dst"
    return 0
}

install_local_runtime() {
    if [[ -z "$SOURCE_REPO_DIR" ]]; then
        tag_ok "Running from installed KaliGhost runtime (${INSTALLED_CLI} & ${DATA_DIR})"
        check_local_bin_path
        return 0
    fi

    mkdir -p "$LOCAL_BIN_DIR" "$INSTALLED_SCRIPTS_DIR"

    local changed=0
    if install_file_if_changed "$SCRIPT_PATH" "$INSTALLED_CLI" 755; then
        changed=1
    fi
    if install_file_if_changed "${SOURCE_REPO_DIR}/Dockerfile" "${DATA_DIR}/Dockerfile" 644; then
        changed=1
    fi
    if [[ -f "${SOURCE_REPO_DIR}/Dockerfile.arch" ]]; then
        if install_file_if_changed "${SOURCE_REPO_DIR}/Dockerfile.arch" "${DATA_DIR}/Dockerfile.arch" 644; then
            changed=1
        fi
    fi
    if [[ -f "${SOURCE_REPO_DIR}/.dockerignore" ]]; then
        if install_file_if_changed "${SOURCE_REPO_DIR}/.dockerignore" "${DATA_DIR}/.dockerignore" 644; then
            changed=1
        fi
    fi

    local script_name mode
    for script_name in init.sh wifi-bridge.sh usb-passthrough.sh pentest.sh pentest-posix.sh; do
        case "$script_name" in
            init.sh|wifi-bridge.sh|usb-passthrough.sh) mode=755 ;;
            *)                                         mode=644 ;;
        esac
        if install_file_if_changed "${SOURCE_REPO_DIR}/scripts/${script_name}" "${INSTALLED_SCRIPTS_DIR}/${script_name}" "$mode"; then
            changed=1
        fi
    done

    if [[ "$changed" -eq 0 ]]; then
        tag_ok "Persistent install already up to date (${INSTALLED_CLI} & ${INSTALLED_SCRIPTS_DIR})"
    else
        tag_ok "Installed KaliGhost CLI to ${INSTALLED_CLI} (0755)"
        tag_ok "Installed helpers to ${INSTALLED_SCRIPTS_DIR}"
    fi
    check_local_bin_path
}

shell_integration_present() {
    local target_file="$1"
    [[ -f "$target_file" ]] || return 1
    grep -Eq '\.local/share/kalighost/scripts/pentest|\.local/bin/kalighost' "$target_file" 2>/dev/null
}

write_shell_integration() {
    local sh_name="$1"
    local target_file="$2"

    if shell_integration_present "$target_file"; then
        if [[ "$sh_name" == "fish" ]] && ! grep -Fq 'function pentest-usb' "$target_file" 2>/dev/null; then
            cat >> "$target_file" <<EOF

function pentest-usb --description 'Pass host USB/Wi-Fi/serial devices into KaliGhost container'
    "${INSTALLED_CLI}" usb \$argv
end
EOF
            tag_ok "Added pentest-usb helper to existing fish integration in ${target_file}"
            return 0
        fi
        tag_ok "Shell integration already configured in ${target_file}"
        return 0
    fi

    if [[ -f "$target_file" ]] && grep -Eq 'scripts/pentest\.sh' "$target_file" 2>/dev/null && ! shell_integration_present "$target_file"; then
        tag_warn "Found legacy repo-path reference in ${target_file}; consider removing the old line after verifying ~/.local/share/kalighost."
    fi

    case "$sh_name" in
        bash|zsh)
            printf '\n# KaliGhost shell integration\nsource "%s"\n' "$PERSISTENT_PENTEST_SCRIPT" >> "$target_file"
            tag_ok "Configured ${sh_name} integration in ${target_file} -> ${PERSISTENT_PENTEST_SCRIPT}"
            tag_info "Reload with: source ${target_file}"
            ;;
        ksh|dash)
            printf '\n# KaliGhost shell integration (%s)\nKALIGHOST_BIN="%s"\n. "%s"\n' \
                "$sh_name" "$INSTALLED_CLI" "$PERSISTENT_POSIX_SCRIPT" >> "$target_file"
            tag_ok "Configured ${sh_name} integration in ${target_file} -> ${PERSISTENT_POSIX_SCRIPT}"
            tag_info "Reload with: . ${target_file}"
            ;;
        fish)
            mkdir -p "$(dirname "$target_file")"
            cat > "$target_file" <<EOF
# KaliGhost shell integration (Fish)
function pentest --description 'Start KaliGhost environment'
    "${INSTALLED_CLI}" start \$argv
end

function pentest-stop --description 'Stop KaliGhost environment'
    "${INSTALLED_CLI}" stop \$argv
end

function pentest-renew --description 'Renew DHCP lease in KaliGhost container'
    "${INSTALLED_CLI}" renew \$argv
end

function pentest-status --description 'Show KaliGhost environment status'
    "${INSTALLED_CLI}" status \$argv
end

function pentest-usb --description 'Pass host USB/Wi-Fi/serial devices into KaliGhost container'
    "${INSTALLED_CLI}" usb \$argv
end
EOF
            tag_ok "Configured fish integration in ${target_file} -> ${INSTALLED_CLI}"
            tag_info "Auto-loaded in new fish sessions."
            ;;
    esac
}

offer_shell_rc_integration() {
    local current_shell
    current_shell="$(basename "${SHELL:-}")"

    local -a detected_shells=()
    local -a detected_files=()
    local -a menu_rows=()
    local sh_name sh_file badge status_tag row
    local default_idx=-1
    local idx=0

    for sh_name in bash zsh fish dash ksh; do
        host_shell_installed "$sh_name" || continue
        sh_file="$(shell_target_file "$sh_name")"
        detected_shells+=("$sh_name")
        detected_files+=("$sh_file")

        badge=""
        [[ "$sh_name" == "$current_shell" ]] && badge=" ★ current"
        status_tag=""
        if shell_integration_present "$sh_file"; then
            status_tag=" [configured]"
        fi

        row="$(printf '%-6s %-42s%s%s' "$sh_name" "$sh_file" "$badge" "$status_tag")"
        menu_rows+=("$row")

        if [[ "$sh_name" == "$current_shell" && -z "$status_tag" ]]; then
            default_idx="$idx"
        fi
        idx=$((idx + 1))
    done

    local skip_idx="$idx"
    menu_rows+=("Skip / Do not configure shell integration")
    if [[ "$default_idx" -lt 0 ]]; then
        default_idx="$skip_idx"
    fi

    if [[ "${#detected_shells[@]}" -eq 0 ]]; then
        tag_warn "No supported host shells (bash/zsh/fish/dash/ksh) detected."
        return 0
    fi

    if [[ "$ASSUME_YES" -eq 1 || ! -t 0 || ! -t 1 ]]; then
        tag_info "Skipping interactive host shell integration (run ./kalighost.sh setup interactively to select a shell)."
        return 0
    fi

    printf '\n'
    if ! select_menu "Select host shell to configure pentest helpers:" "$default_idx" "${menu_rows[@]}"; then
        tag_info "Skipped host shell integration."
        return 0
    fi

    if [[ "$MENU_SELECTED_IDX" -eq "$skip_idx" ]]; then
        tag_info "Skipped host shell integration. You can always run: kalighost start"
        return 0
    fi

    local chosen_shell="${detected_shells[$MENU_SELECTED_IDX]}"
    local chosen_file="${detected_files[$MENU_SELECTED_IDX]}"
    write_shell_integration "$chosen_shell" "$chosen_file"
}

dispatcher_installed_iface() {
    [[ -x "$KALIGHOST_DISPATCHER" && -x "$INSTALLED_WIFI_BIN" ]] || return 1
    sed -nE 's/^TARGET_IFACE="([^"]+)"$/\1/p' "$KALIGHOST_DISPATCHER" 2>/dev/null | head -n1
}

cmd_setup() {
    _extract_positional_target
    render_screen "Step 1/4 · Preflight & Network Interface"
    preflight_gatekeeper
    select_parent_interface

    if is_wireless_iface "$PARENT_IFACE" && ! command -v nft >/dev/null 2>&1; then
        die "Selected wireless interface '${PARENT_IFACE}' requires nftables ('nft' >= 1.0)."
    fi

    if [[ "$DRY_RUN" -eq 0 && "$ASSUME_YES" -eq 0 && -t 0 && -t 1 ]]; then
        render_screen "Step 2/4 · Profile & Customization  |  Parent: ${PARENT_IFACE} ($(iface_type_label "$PARENT_IFACE"))"
    fi
    select_setup_profile
    run_wizard

    # Always detect OCI distro / AUR label mismatches (including --yes and --dry-run)
    if [[ "$REBUILD_IMAGE" -eq 0 ]] && docker image inspect "$PENTEST_IMAGE" >/dev/null 2>&1; then
        local chk_distro chk_aur
        chk_distro="$(docker image inspect -f '{{index .Config.Labels "org.kalighost.distro"}}' "$PENTEST_IMAGE" 2>/dev/null || true)"
        chk_aur="$(docker image inspect -f '{{index .Config.Labels "org.kalighost.aur_helper"}}' "$PENTEST_IMAGE" 2>/dev/null || true)"
        [[ -z "$chk_distro" ]] && chk_distro="kali"
        [[ -z "$chk_aur" ]] && chk_aur="none"
        if [[ "$chk_distro" != "$BASE_DISTRO" ]] || [[ "$BASE_DISTRO" == "arch" && "$chk_aur" != "$AUR_HELPER" ]]; then
            tag_warn "Existing image '${PENTEST_IMAGE}' (${chk_distro}/${chk_aur}) differs from requested (${BASE_DISTRO}/${AUR_HELPER}); scheduling rebuild."
            REBUILD_IMAGE=1
        fi
    fi

    local need_recreate_net=0
    local need_recreate_container=0
    if docker network inspect "$PENTEST_NETWORK" >/dev/null 2>&1; then
        local cur_parent cur_ipam cur_subnet
        cur_parent="$(docker network inspect -f '{{index .Options "parent"}}' "$PENTEST_NETWORK" 2>/dev/null || true)"
        cur_ipam="$(docker network inspect -f '{{.IPAM.Driver}}' "$PENTEST_NETWORK" 2>/dev/null || true)"
        cur_subnet="$(docker network inspect -f '{{if .IPAM.Config}}{{(index .IPAM.Config 0).Subnet}}{{end}}' "$PENTEST_NETWORK" 2>/dev/null || true)"
        if [[ "$cur_parent" != "$PARENT_IFACE" || ( "$cur_ipam" != "null" && "$cur_subnet" != "198.18.250.0/24" ) ]]; then
            need_recreate_net=1
        fi
    fi

    # Detect existing container missing --security-opt label=disable on SELinux hosts
    if docker container inspect "$PENTEST_CONTAINER" >/dev/null 2>&1; then
        if [[ "$REBUILD_IMAGE" -eq 1 ]]; then
            need_recreate_container=1
        elif selinux_is_active; then
            local sec_opts
            sec_opts="$(docker inspect -f '{{.HostConfig.SecurityOpt}}' "$PENTEST_CONTAINER" 2>/dev/null || true)"
            if [[ "$sec_opts" != *"label=disable"* ]]; then
                tag_warn "Existing container '${PENTEST_CONTAINER}' is missing '--security-opt label=disable' (SELinux blocks /tmp/.X11-unix for Kitty)."
                if [[ "$DRY_RUN" -eq 1 ]]; then
                    need_recreate_container=1
                elif confirm_menu "Recreate container '${PENTEST_CONTAINER}' with --security-opt label=disable for X11/Kitty?" "Y"; then
                    need_recreate_container=1
                fi
            fi
        fi
    fi

    local img_plan_label net_plan_label pw_plan_label
    if [[ "$REBUILD_IMAGE" -eq 1 ]]; then
        img_plan_label="rebuild"
    elif docker image inspect "$PENTEST_IMAGE" >/dev/null 2>&1; then
        img_plan_label="reuse existing"
    else
        img_plan_label="build"
    fi

    if [[ "$need_recreate_net" -eq 1 ]]; then
        net_plan_label="recreate decoupled DHCP"
    elif docker network inspect "$PENTEST_NETWORK" >/dev/null 2>&1; then
        net_plan_label="reuse decoupled DHCP"
    else
        net_plan_label="create decoupled DHCP"
    fi

    if [[ -n "${USER_PASSWORD:-}" ]]; then
        pw_plan_label="apply via docker exec chpasswd (not stored)"
    else
        pw_plan_label="keep existing / unchanged"
    fi

    local container_plan_label="create"
    if [[ "$need_recreate_container" -eq 1 ]]; then
        container_plan_label="recreate"
    elif docker container inspect "$PENTEST_CONTAINER" >/dev/null 2>&1; then
        container_plan_label="reuse existing"
    fi

    if [[ "$DRY_RUN" -eq 0 && "$ASSUME_YES" -eq 0 && -t 0 && -t 1 ]]; then
        render_screen "Step 3/4 · Review Execution Plan"
    fi
    print_section "Execution Plan"
    tag_plan "Configuration, persistent install & Docker environment:"
    table_row "CLI binary" "${INSTALLED_CLI} (0755)"
    table_row "Helper scripts" "${INSTALLED_SCRIPTS_DIR}/"
    table_row "Global config" "${CONFIG_FILE} (0600 — network/interface)"
    table_row "Profile config" "${ACTIVE_PROFILE_FILE} (0600 — no secrets)"
    table_row "Base distro" "$(distro_display_name "$BASE_DISTRO" "$AUR_HELPER")"
    table_row "Parent interface" "${PARENT_IFACE} ($(iface_type_label "$PARENT_IFACE"))"
    table_row "Container / Hostname" "${PENTEST_CONTAINER} (${container_plan_label}) / ${PENTEST_HOSTNAME}"
    if selinux_is_active; then
        table_row "X11 / SELinux" "--security-opt label=disable (SELinux: $(getenforce 2>/dev/null || printf 'active')), -v /tmp/.X11-unix:/tmp/.X11-unix (no :z/:Z)"
    else
        table_row "X11 / GUI" "-v /tmp/.X11-unix:/tmp/.X11-unix"
    fi
    table_row "User / Shell" "${PENTEST_USER} / ${USER_SHELL}"
    table_row "Docker image" "${PENTEST_IMAGE} (${img_plan_label})"
    table_row "Macvlan network" "${PENTEST_NETWORK} (${net_plan_label})"
    table_row "Workspace dir" "$(format_workspace_label)"
    table_row "Password" "${pw_plan_label}"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        print_section "Dry-Run Preview (Persistent Install & PATH)"
        table_row "Target binary" "${INSTALLED_CLI} ($([[ -x "$INSTALLED_CLI" ]] && printf 'installed' || printf 'will install'))"
        table_row "Target helpers" "${INSTALLED_SCRIPTS_DIR} ($([[ -d "$INSTALLED_SCRIPTS_DIR" ]] && printf 'present' || printf 'will create'))"
        check_local_bin_path

        print_section "Dry-Run Preview (scripts/init.sh)"
        local -a init_dry_args=(--dry-run --distro "$BASE_DISTRO")
        [[ "$BASE_DISTRO" == "arch" ]] && init_dry_args+=(--aur-helper "$AUR_HELPER")
        [[ "$REBUILD_IMAGE" -eq 1 ]] && init_dry_args+=(--build)
        [[ "$need_recreate_net" -eq 1 ]] && init_dry_args+=(--recreate-network)
        [[ "$need_recreate_container" -eq 1 ]] && init_dry_args+=(--recreate)

        BASE_DISTRO="$BASE_DISTRO" \
        AUR_HELPER="$AUR_HELPER" \
        KALIGHOST_PROFILE="$ACTIVE_PROFILE" \
        KALIGHOST_PROFILE_FILE="$ACTIVE_PROFILE_FILE" \
        PENTEST_USER="$PENTEST_USER" \
        USER_SHELL="$USER_SHELL" \
        PENTEST_CONTAINER="$PENTEST_CONTAINER" \
        PENTEST_HOSTNAME="$PENTEST_HOSTNAME" \
        PENTEST_NETWORK="$PENTEST_NETWORK" \
        PENTEST_IMAGE="$PENTEST_IMAGE" \
        WORKSPACE_DIR="$WORKSPACE_DIR" \
        PARENT_IFACE="$PARENT_IFACE" \
            "$INIT_SCRIPT" "${init_dry_args[@]}" || true

        if is_wireless_iface "$PARENT_IFACE"; then
            print_section "Dry-Run Preview (scripts/wifi-bridge.sh)"
            "$WIFI_BRIDGE_SCRIPT" setup "$PARENT_IFACE" --dry-run || true
            if [[ -d /etc/NetworkManager/dispatcher.d ]]; then
                local dry_disp_iface=""
                if dry_disp_iface="$(dispatcher_installed_iface)" && [[ "$dry_disp_iface" == "$PARENT_IFACE" ]]; then
                    tag_ok "Complementary NM dispatcher already installed for ${PARENT_IFACE} (${KALIGHOST_DISPATCHER})"
                else
                    "$WIFI_BRIDGE_SCRIPT" install-nm-dispatcher "$PARENT_IFACE" --dry-run || true
                fi
            fi
        fi

        print_section "Dry-Run Preview (Host Shell Integration -> ~/.local)"
        local sh_name sh_file sh_status
        for sh_name in bash zsh fish dash ksh; do
            host_shell_installed "$sh_name" || continue
            sh_file="$(shell_target_file "$sh_name")"
            if shell_integration_present "$sh_file"; then
                sh_status="already configured (~/.local)"
            else
                sh_status="available -> ~/.local/share/kalighost & ~/.local/bin/kalighost"
            fi
            table_row "${sh_name}" "${sh_file} (${sh_status})"
        done

        printf '\n'
        tag_info "[DRY-RUN] No configuration files, ~/.local installs, containers, networks, or host hooks were modified."
        return 0
    fi

    printf '\n'
    if ! confirm_menu "Proceed with the setup plan above?" "N"; then
        unset USER_PASSWORD
        tag_info "Setup cancelled. No changes were applied."
        return 0
    fi

    if [[ "$ASSUME_YES" -eq 0 && -t 0 && -t 1 ]]; then
        render_screen "Step 4/4 · Applying Setup & Optional Integrations"
    fi

    print_section "Applying Setup"
    install_local_runtime
    save_config

    local img_ready=0 net_ready=0 container_ready=0
    if [[ "$REBUILD_IMAGE" -eq 0 ]] && docker image inspect "$PENTEST_IMAGE" >/dev/null 2>&1; then
        img_ready=1
        tag_ok "Docker image '${PENTEST_IMAGE}' already exists (reusing)"
    fi
    if [[ "$need_recreate_net" -eq 0 ]] && docker network inspect "$PENTEST_NETWORK" >/dev/null 2>&1; then
        net_ready=1
        tag_ok "Docker macvlan network '${PENTEST_NETWORK}' already configured on ${PARENT_IFACE} (reusing)"
    fi
    if [[ "$need_recreate_container" -eq 0 ]] && docker container inspect "$PENTEST_CONTAINER" >/dev/null 2>&1; then
        container_ready=1
        tag_ok "Container '${PENTEST_CONTAINER}' already exists (reusing)"
    fi

    if [[ "$img_ready" -eq 0 || "$net_ready" -eq 0 || "$container_ready" -eq 0 ]]; then
        local -a init_args=(--yes --distro "$BASE_DISTRO")
        [[ "$BASE_DISTRO" == "arch" ]] && init_args+=(--aur-helper "$AUR_HELPER")
        [[ "$REBUILD_IMAGE" -eq 1 ]] && init_args+=(--build)
        [[ "$need_recreate_net" -eq 1 ]] && init_args+=(--recreate-network)
        [[ "$need_recreate_container" -eq 1 ]] && init_args+=(--recreate)

        if [[ "$img_ready" -eq 0 ]]; then
            # Stream build output directly so progress is visible
            BASE_DISTRO="$BASE_DISTRO" \
            AUR_HELPER="$AUR_HELPER" \
            KALIGHOST_PROFILE="$ACTIVE_PROFILE" \
            KALIGHOST_PROFILE_FILE="$ACTIVE_PROFILE_FILE" \
            PENTEST_USER="$PENTEST_USER" \
            USER_SHELL="$USER_SHELL" \
            PENTEST_CONTAINER="$PENTEST_CONTAINER" \
            PENTEST_HOSTNAME="$PENTEST_HOSTNAME" \
            PENTEST_NETWORK="$PENTEST_NETWORK" \
            PENTEST_IMAGE="$PENTEST_IMAGE" \
            WORKSPACE_DIR="$WORKSPACE_DIR" \
            PARENT_IFACE="$PARENT_IFACE" \
                "$INIT_SCRIPT" "${init_args[@]}"
        else
            run_with_spinner "Initializing Docker macvlan network & container (${PENTEST_CONTAINER})" \
                env \
                BASE_DISTRO="$BASE_DISTRO" \
                AUR_HELPER="$AUR_HELPER" \
                KALIGHOST_PROFILE="$ACTIVE_PROFILE" \
                KALIGHOST_PROFILE_FILE="$ACTIVE_PROFILE_FILE" \
                PENTEST_USER="$PENTEST_USER" \
                USER_SHELL="$USER_SHELL" \
                PENTEST_CONTAINER="$PENTEST_CONTAINER" \
                PENTEST_HOSTNAME="$PENTEST_HOSTNAME" \
                PENTEST_NETWORK="$PENTEST_NETWORK" \
                PENTEST_IMAGE="$PENTEST_IMAGE" \
                WORKSPACE_DIR="$WORKSPACE_DIR" \
                PARENT_IFACE="$PARENT_IFACE" \
                "$INIT_SCRIPT" "${init_args[@]}"
        fi
    else
        tag_ok "Docker image, macvlan network, and container are already configured (nothing to recreate)"
    fi

    if [[ -n "${USER_PASSWORD:-}" ]]; then
        apply_container_password_and_shell
    fi

    print_section "Optional Integrations"
    if is_wireless_iface "$PARENT_IFACE" && [[ -d /etc/NetworkManager/dispatcher.d ]]; then
        local disp_iface=""
        if disp_iface="$(dispatcher_installed_iface)" && [[ "$disp_iface" == "$PARENT_IFACE" ]]; then
            tag_ok "Complementary NM dispatcher already installed for ${PARENT_IFACE} (${KALIGHOST_DISPATCHER})"
        elif [[ -n "$disp_iface" ]]; then
            tag_warn "NM dispatcher is currently configured for '${disp_iface}', but selected interface is '${PARENT_IFACE}'."
            if confirm_menu "Update complementary NM dispatcher (${KALIGHOST_DISPATCHER}) for ${PARENT_IFACE}?" "Y"; then
                local -a disp_args=("$PARENT_IFACE")
                [[ "$ASSUME_YES" -eq 1 ]] && disp_args+=(--yes)
                run_root "$WIFI_BRIDGE_SCRIPT" install-nm-dispatcher "${disp_args[@]}"
            else
                tag_info "Kept existing NM dispatcher for ${disp_iface}."
            fi
        else
            if confirm_menu "Install complementary NM dispatcher (${KALIGHOST_DISPATCHER}) for ${PARENT_IFACE}?" "N"; then
                local -a disp_args=("$PARENT_IFACE")
                [[ "$ASSUME_YES" -eq 1 ]] && disp_args+=(--yes)
                run_root "$WIFI_BRIDGE_SCRIPT" install-nm-dispatcher "${disp_args[@]}"
            else
                tag_info "Skipped NM dispatcher installation."
            fi
        fi
    fi

    offer_shell_rc_integration

    print_section "Setup Summary"
    table_row "CLI binary" "${INSTALLED_CLI}"
    table_row "Helper scripts" "${INSTALLED_SCRIPTS_DIR}"
    table_row "Global config" "${CONFIG_FILE}"
    table_row "Profile config" "${ACTIVE_PROFILE_FILE}"
    table_row "Base distro" "$(distro_display_name "$BASE_DISTRO" "$AUR_HELPER")"
    table_row "Parent Interface" "${PARENT_IFACE} ($(iface_type_label "$PARENT_IFACE"))"
    table_row "Container" "${PENTEST_CONTAINER} (user: ${PENTEST_USER}, shell: ${USER_SHELL})"
    table_row "Network" "${PENTEST_NETWORK} (macvlan, dynamic DHCP)"
    table_row "Next command" "kalighost start ${ACTIVE_PROFILE}   (or: pentest)"
}

# ------------------------------------------------------------------------------
# Subcommands: start / stop / restart / renew (dynamic target dispatch)
# ------------------------------------------------------------------------------
_extract_positional_target() {
    local -a remaining=()
    local arg
    for arg in "${SUBCMD_ARGS[@]+"${SUBCMD_ARGS[@]}"}"; do
        if [[ -z "$TARGET_SELECTOR" && "$arg" != -* ]]; then
            TARGET_SELECTOR="$arg"
        else
            remaining+=("$arg")
        fi
    done
    SUBCMD_ARGS=("${remaining[@]+"${remaining[@]}"}")
}

cmd_start() {
    _extract_positional_target
    resolve_targets "single_existing" "Select container to start:"
    load_profile_config "${RESOLVED_TARGETS[0]}"

    local -a start_args=()
    [[ "$VERBOSE" -eq 1 ]] && start_args+=(--verbose)
    if (( ${#SUBCMD_ARGS[@]} > 0 )); then
        start_args+=("${SUBCMD_ARGS[@]}")
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
        tag_plan "[DRY-RUN] Would start container '${PENTEST_CONTAINER}' ($(distro_display_name "$BASE_DISTRO" "$AUR_HELPER"), network: ${PENTEST_NETWORK}, user: ${PENTEST_USER}${VERBOSE:+, verbose=${VERBOSE}})."
        return 0
    fi
    # shellcheck disable=SC1090
    source "$PENTEST_SCRIPT"
    _KALIGHOST_INTERNAL_RUNTIME=1 \
    KALIGHOST_PROFILE_FILE="$ACTIVE_PROFILE_FILE" \
    PENTEST_CONTAINER="$PENTEST_CONTAINER" \
    PENTEST_NETWORK="$PENTEST_NETWORK" \
    PENTEST_USER="$PENTEST_USER" \
    PENTEST_HOSTNAME="$PENTEST_HOSTNAME" \
    USER_SHELL="$USER_SHELL" \
    PENTEST_IMAGE="$PENTEST_IMAGE" \
    WORKSPACE_DIR="$WORKSPACE_DIR" \
    PENTEST_WIFI_BRIDGE_SCRIPT="$WIFI_BRIDGE_SCRIPT" \
        pentest ${start_args[@]+"${start_args[@]}"}
}

cmd_stop() {
    _extract_positional_target
    resolve_targets "multi_stop" "Select container(s) to stop:"

    local target
    for target in "${RESOLVED_TARGETS[@]}"; do
        load_profile_config "$target"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            tag_plan "[DRY-RUN] Would stop DHCP watcher and container '${PENTEST_CONTAINER}' and remove its MAC from wifi_bridge."
            continue
        fi
        # shellcheck disable=SC1090
        source "$PENTEST_SCRIPT"
        _KALIGHOST_INTERNAL_RUNTIME=1 \
        KALIGHOST_PROFILE_FILE="$ACTIVE_PROFILE_FILE" \
        PENTEST_CONTAINER="$PENTEST_CONTAINER" \
        PENTEST_NETWORK="$PENTEST_NETWORK" \
        PENTEST_USER="$PENTEST_USER" \
        PENTEST_HOSTNAME="$PENTEST_HOSTNAME" \
        USER_SHELL="$USER_SHELL" \
        PENTEST_IMAGE="$PENTEST_IMAGE" \
        WORKSPACE_DIR="$WORKSPACE_DIR" \
        PENTEST_WIFI_BRIDGE_SCRIPT="$WIFI_BRIDGE_SCRIPT" \
            pentest-stop
    done
}

cmd_restart() {
    _extract_positional_target
    resolve_targets "multi_existing" "Select container(s) to restart:"

    local -a start_args=()
    [[ "$VERBOSE" -eq 1 ]] && start_args+=(--verbose)
    if (( ${#SUBCMD_ARGS[@]} > 0 )); then
        start_args+=("${SUBCMD_ARGS[@]}")
    fi

    local target
    for target in "${RESOLVED_TARGETS[@]}"; do
        load_profile_config "$target"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            tag_plan "[DRY-RUN] Would stop and restart container '${PENTEST_CONTAINER}' ($(distro_display_name "$BASE_DISTRO" "$AUR_HELPER"), network: ${PENTEST_NETWORK}, user: ${PENTEST_USER}${VERBOSE:+, verbose=${VERBOSE}})."
            continue
        fi
        # shellcheck disable=SC1090
        source "$PENTEST_SCRIPT"
        _KALIGHOST_INTERNAL_RUNTIME=1 \
        KALIGHOST_PROFILE_FILE="$ACTIVE_PROFILE_FILE" \
        PENTEST_CONTAINER="$PENTEST_CONTAINER" \
        PENTEST_NETWORK="$PENTEST_NETWORK" \
        PENTEST_USER="$PENTEST_USER" \
        PENTEST_HOSTNAME="$PENTEST_HOSTNAME" \
        USER_SHELL="$USER_SHELL" \
        PENTEST_IMAGE="$PENTEST_IMAGE" \
        WORKSPACE_DIR="$WORKSPACE_DIR" \
        PENTEST_WIFI_BRIDGE_SCRIPT="$WIFI_BRIDGE_SCRIPT" \
            pentest-stop
        _KALIGHOST_INTERNAL_RUNTIME=1 \
        KALIGHOST_PROFILE_FILE="$ACTIVE_PROFILE_FILE" \
        PENTEST_CONTAINER="$PENTEST_CONTAINER" \
        PENTEST_NETWORK="$PENTEST_NETWORK" \
        PENTEST_USER="$PENTEST_USER" \
        PENTEST_HOSTNAME="$PENTEST_HOSTNAME" \
        USER_SHELL="$USER_SHELL" \
        PENTEST_IMAGE="$PENTEST_IMAGE" \
        WORKSPACE_DIR="$WORKSPACE_DIR" \
        PENTEST_WIFI_BRIDGE_SCRIPT="$WIFI_BRIDGE_SCRIPT" \
            pentest ${start_args[@]+"${start_args[@]}"}
    done
}

cmd_renew() {
    _extract_positional_target
    resolve_targets "multi_running" "Select running container(s) to renew DHCP:"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        local target
        for target in "${RESOLVED_TARGETS[@]}"; do
            load_profile_config "$target"
            tag_plan "[DRY-RUN] Would renew dynamic DHCP lease inside '${PENTEST_CONTAINER}' (network: ${PENTEST_NETWORK})."
        done
        return 0
    fi

    if [[ "${EUID}" -ne 0 ]] && is_wireless_iface "${PARENT_IFACE:-$(detect_default_iface)}"; then
        sudo -v || return 1
    fi

    # shellcheck disable=SC1090
    source "$PENTEST_SCRIPT"
    local target renew_msg
    for target in "${RESOLVED_TARGETS[@]}"; do
        load_profile_config "$target"
        renew_msg="Renewing dynamic DHCP lease inside ${PENTEST_CONTAINER}"
        _KALIGHOST_INTERNAL_RUNTIME=1 \
        KALIGHOST_PROFILE_FILE="$ACTIVE_PROFILE_FILE" \
        PENTEST_WIFI_BRIDGE_SCRIPT="$WIFI_BRIDGE_SCRIPT" \
            run_with_spinner "$renew_msg" pentest-renew
    done
}

cmd_usb() {
    [[ -x "$USB_SCRIPT" ]] || die "USB passthrough helper not found or not executable: ${USB_SCRIPT}"
    _extract_positional_target

    local is_list_mode=0 arg
    for arg in "${SUBCMD_ARGS[@]+"${SUBCMD_ARGS[@]}"}"; do
        [[ "$arg" == "--list" || "$arg" == "-l" ]] && is_list_mode=1
    done

    local -a all_managed=()
    local p cname
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        cname="$(profile_container_name "$p")"
        all_managed+=("$cname")
    done < <(discover_managed_profiles)

    if [[ "$is_list_mode" -eq 1 && -z "$TARGET_SELECTOR" ]]; then
        # --list never prompts: prefer first running container, else first existing, else default
        local picked=""
        while IFS= read -r p; do
            [[ -n "$p" ]] || continue
            if [[ "$(profile_running_state "$p")" == "running" ]]; then
                picked="$p"
                break
            fi
            [[ -z "$picked" ]] && picked="$p"
        done < <(discover_existing_profiles)
        load_profile_config "${picked:-kalighost}"
    else
        resolve_targets "single_existing" "Select target container for USB / hardware passthrough:"
        load_profile_config "${RESOLVED_TARGETS[0]}"
    fi

    local -a usb_args=()
    [[ "$DRY_RUN" -eq 1 ]] && usb_args+=(--dry-run)
    [[ "$ASSUME_YES" -eq 1 ]] && usb_args+=(--yes)
    [[ "$NO_COLOR_FLAG" -eq 1 ]] && usb_args+=(--no-color)
    if (( ${#SUBCMD_ARGS[@]} > 0 )); then
        usb_args+=("${SUBCMD_ARGS[@]}")
    fi

    local managed_csv=""
    if (( ${#all_managed[@]} > 0 )); then
        managed_csv="$(IFS=,; printf '%s' "${all_managed[*]}")"
    fi

    KALIGHOST_PROFILE="$ACTIVE_PROFILE" \
    KALIGHOST_PROFILE_FILE="$ACTIVE_PROFILE_FILE" \
    KALIGHOST_MANAGED_CONTAINERS="$managed_csv" \
    PENTEST_USER="$PENTEST_USER" \
    PENTEST_CONTAINER="$PENTEST_CONTAINER" \
    PENTEST_NETWORK="$PENTEST_NETWORK" \
    PARENT_IFACE="$PARENT_IFACE" \
        "$USB_SCRIPT" ${usb_args[@]+"${usb_args[@]}"}
}

# ------------------------------------------------------------------------------
# Subcommand: status (shows all installed profiles without prompting)
# ------------------------------------------------------------------------------
_render_container_status_block() {
    local profile="$1"
    load_profile_config "$profile"

    print_section "Container · ${PENTEST_CONTAINER} ($(distro_display_name "$BASE_DISTRO" "$AUR_HELPER"))"
    if [[ -f "$ACTIVE_PROFILE_FILE" ]]; then
        local p_mode
        p_mode="$(stat -c '%a' "$ACTIVE_PROFILE_FILE" 2>/dev/null || printf '?')"
        table_row "Profile config" "${C_GREEN}${ACTIVE_PROFILE_FILE}${C_RESET} (mode ${p_mode})"
    else
        table_row "Profile config" "${C_SLATE}legacy / defaults${C_RESET}"
    fi
    table_row "Container / Hostname" "${PENTEST_CONTAINER} / ${PENTEST_HOSTNAME}"
    table_row "User / Shell" "${PENTEST_USER} / ${USER_SHELL}"
    table_row "Image" "${PENTEST_IMAGE}"
    table_row "Workspace dir" "$(format_workspace_label)"

    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
        tag_err "Docker daemon not reachable."
        return 0
    elif ! docker container inspect "$PENTEST_CONTAINER" >/dev/null 2>&1; then
        table_row "Container state" "${C_YELLOW}not created${C_RESET}"
        return 0
    fi

    local running state_label live_ip live_mac tun_info watcher_info
    running="$(docker inspect -f '{{.State.Running}}' "$PENTEST_CONTAINER" 2>/dev/null || printf 'false')"
    if [[ "$running" == "true" ]]; then
        state_label="${C_GREEN}running${C_RESET}"
        live_ip="$(docker exec "$PENTEST_CONTAINER" sh -c "ip -4 -o addr show dev eth0 scope global 2>/dev/null | awk '{print \$4}' | head -n1" 2>/dev/null || true)"
        live_mac="$(docker inspect -f "{{with index .NetworkSettings.Networks \"${PENTEST_NETWORK}\"}}{{.MacAddress}}{{end}}" "$PENTEST_CONTAINER" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
        if [[ -z "$live_mac" ]]; then
            live_mac="$(docker exec "$PENTEST_CONTAINER" cat /sys/class/net/eth0/address 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
        fi

        if docker exec "$PENTEST_CONTAINER" ip link show dev tun0 >/dev/null 2>&1; then
            local tun_ip
            tun_ip="$(docker exec "$PENTEST_CONTAINER" sh -c "ip -4 -o addr show dev tun0 2>/dev/null | awk '{print \$4}' | head -n1" 2>/dev/null || true)"
            tun_info="${C_GREEN}ACTIVE${C_RESET} (${tun_ip:-up})"
        else
            tun_info="${C_SLATE}inactive${C_RESET}"
        fi

        local wpid
        wpid="$(docker exec -u root "$PENTEST_CONTAINER" sh -c 'cat /run/kalighost-dhcp-watch.pid 2>/dev/null || cat /run/kali-dhcp-watch.pid 2>/dev/null || true' 2>/dev/null || true)"
        if [[ -n "$wpid" ]] && docker exec -u root "$PENTEST_CONTAINER" kill -0 "$wpid" >/dev/null 2>&1; then
            watcher_info="${C_GREEN}running${C_RESET} (PID ${wpid})"
        else
            watcher_info="${C_YELLOW}stopped${C_RESET}"
        fi
    else
        state_label="${C_YELLOW}stopped${C_RESET}"
        live_ip="-"
        live_mac="-"
        tun_info="-"
        watcher_info="-"
    fi

    table_row "Container state" "$state_label"
    table_row "eth0 DHCP IPv4" "${live_ip:-none}"
    table_row "eth0 MAC" "${live_mac:-unknown}"
    table_row "VPN (tun0)" "$tun_info"
    table_row "DHCP link watcher" "$watcher_info"
}

cmd_status() {
    _extract_positional_target
    render_screen "Runtime Diagnostics"

    print_section "Active Configuration & Install"
    local st_family st_distro st_mgr
    st_family="$(detect_distro_family)"
    st_distro="$(detect_distro_name)"
    st_mgr="$(detect_pkg_manager "$st_family")"
    table_row "Host distro" "${st_distro} (family: ${st_family}, pkg: ${st_mgr})"
    if [[ -x "$INSTALLED_CLI" ]]; then
        table_row "CLI binary" "${C_GREEN}${INSTALLED_CLI}${C_RESET}"
    else
        table_row "CLI binary" "${C_YELLOW}not installed yet${C_RESET} (run ./kalighost.sh setup)"
    fi
    if [[ -d "$INSTALLED_SCRIPTS_DIR" ]]; then
        table_row "Helper scripts" "${C_GREEN}${INSTALLED_SCRIPTS_DIR}${C_RESET}"
    else
        table_row "Helper scripts" "${C_YELLOW}not installed yet${C_RESET}"
    fi
    if [[ -f "$CONFIG_FILE" ]]; then
        local cfg_mode
        cfg_mode="$(stat -c '%a' "$CONFIG_FILE" 2>/dev/null || printf '?')"
        table_row "Global config" "${C_GREEN}${CONFIG_FILE}${C_RESET} (mode ${cfg_mode})"
    else
        table_row "Global config" "${C_YELLOW}not created yet${C_RESET} (using defaults; run ./kalighost.sh setup)"
    fi
    table_row "Shared macvlan" "${PENTEST_NETWORK}"

    local -a status_profiles=()
    local p
    if [[ -n "$TARGET_SELECTOR" ]]; then
        status_profiles=("$(normalize_target_alias "$TARGET_SELECTOR")")
    else
        while IFS= read -r p; do
            [[ -n "$p" ]] && status_profiles+=("$p")
        done < <(discover_managed_profiles)
    fi

    if (( ${#status_profiles[@]} == 0 )); then
        print_section "Containers"
        table_row "Installed profiles" "${C_YELLOW}none yet${C_RESET} (run 'kalighost setup' for Kali or Arch + BlackArch)"
    else
        for p in "${status_profiles[@]}"; do
            _render_container_status_block "$p"
        done
    fi

    print_section "Host Parent Interface"
    local eff_iface=""
    if command -v docker >/dev/null 2>&1 && docker network inspect "$PENTEST_NETWORK" >/dev/null 2>&1; then
        eff_iface="$(docker network inspect -f '{{index .Options "parent"}}' "$PENTEST_NETWORK" 2>/dev/null || true)"
    fi
    eff_iface="${eff_iface:-${PARENT_IFACE:-$(detect_default_iface)}}"

    if [[ -n "$eff_iface" ]]; then
        local h_ip h_mac h_state
        h_ip="$(iface_ipv4 "$eff_iface")"
        h_mac="$(iface_mac "$eff_iface")"
        h_state="$(iface_operstate "$eff_iface")"
        table_row "Interface" "${eff_iface} ($(iface_type_label "$eff_iface"), ${h_state})"
        table_row "Host IPv4" "${h_ip:-none}"
        table_row "Host MAC" "${h_mac:-unknown}"
    else
        tag_warn "Could not determine active host interface."
    fi

    print_section "nftables (table netdev wifi_bridge)"
    local nft_dump=""
    local nft_readable=0
    if ! command -v nft >/dev/null 2>&1; then
        table_row "Status" "${C_YELLOW}nft not installed${C_RESET}"
    elif [[ "${EUID}" -eq 0 ]]; then
        nft_readable=1
        nft_dump="$(nft list table netdev wifi_bridge 2>/dev/null || true)"
    elif sudo -n nft list table netdev wifi_bridge >/dev/null 2>&1; then
        nft_readable=1
        nft_dump="$(sudo -n nft list table netdev wifi_bridge 2>/dev/null || true)"
    else
        table_row "Status" "${C_YELLOW}requires root to inspect live table${C_RESET} (run: sudo kalighost status)"
    fi

    if [[ "$nft_readable" -eq 1 ]]; then
        if [[ -z "$nft_dump" ]]; then
            table_row "Status" "${C_YELLOW}not loaded${C_RESET}"
        else
            table_row "Status" "${C_GREEN}loaded${C_RESET}"
            local vm_set dhcp_map ip_map
            vm_set="$(printf '%s\n' "$nft_dump" | awk '/set vm_macs \{/,/\}/' | grep -oE '([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}' | awk 'NR>1{printf ", "} {printf "%s", $0}' || true)"
            dhcp_map="$(printf '%s\n' "$nft_dump" | awk '/map dhcp_chaddr_to_mac \{/,/\}/' | grep -oE '0x[0-9a-fA-F]+[[:space:]]*:[[:space:]]*([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}' | awk 'NR>1{printf "; "} {printf "%s", $0}' || true)"
            ip_map="$(printf '%s\n' "$nft_dump" | awk '/map ip_to_mac \{/,/\}/' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+[[:space:]]*:[[:space:]]*([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}' | awk 'NR>1{printf "; "} {printf "%s", $0}' || true)"
            table_row "vm_macs" "${vm_set:-empty}"
            table_row "dhcp_chaddr_to_mac" "${dhcp_map:-empty}"
            table_row "ip_to_mac" "${ip_map:-empty}"
        fi
    fi

    print_section "NetworkManager Dispatchers"
    if [[ -f "$QEMU_DISPATCHER" ]]; then
        table_row "bridgeqemu" "${C_GREEN}installed${C_RESET} (${QEMU_DISPATCHER})"
    else
        table_row "bridgeqemu" "${C_SLATE}not installed${C_RESET}"
    fi
    if [[ -f "$KALIGHOST_DISPATCHER" ]]; then
        table_row "kalighost" "${C_GREEN}installed${C_RESET} (${KALIGHOST_DISPATCHER})"
    else
        table_row "kalighost" "${C_YELLOW}not installed${C_RESET} (sudo ./scripts/wifi-bridge.sh install-nm-dispatcher)"
    fi
    if [[ -f "$LEGACY_DISPATCHER" ]]; then
        table_row "legacy dispatcher" "${C_YELLOW}found${C_RESET} (${LEGACY_DISPATCHER} — run setup or uninstall to clean)"
    fi
    printf '\n'
}

# ------------------------------------------------------------------------------
# Subcommand: prune-macs
# ------------------------------------------------------------------------------
cmd_prune_macs() {
    local target_iface="${SUBCMD_ARGS[0]:-${PARENT_IFACE:-$(detect_default_iface)}}"
    local -a args=(prune-macs)
    [[ -n "$target_iface" ]] && args+=("$target_iface")
    [[ "$DRY_RUN" -eq 1 ]] && args+=(--dry-run)

    if [[ "$DRY_RUN" -eq 1 ]]; then
        "$WIFI_BRIDGE_SCRIPT" "${args[@]}"
    else
        if [[ "${EUID}" -ne 0 ]]; then
            sudo -v || return 1
        fi
        run_with_spinner "Pruning stale MACs from netdev wifi_bridge" run_root "$WIFI_BRIDGE_SCRIPT" "${args[@]}"
    fi
}

# ------------------------------------------------------------------------------
# Subcommand: uninstall (selective per-container vs full uninstall)
# ------------------------------------------------------------------------------
cmd_uninstall() {
    _extract_positional_target
    render_screen "Uninstall"

    local -a all_profiles=()
    local p
    while IFS= read -r p; do
        [[ -n "$p" ]] && all_profiles+=("$p")
    done < <(discover_managed_profiles)

    resolve_targets "multi_uninstall" "Select container(s) to uninstall:"

    # Compute surviving profiles (not in RESOLVED_TARGETS)
    local -a surviving_profiles=()
    local t matched
    for p in "${all_profiles[@]+"${all_profiles[@]}"}"; do
        matched=0
        for t in "${RESOLVED_TARGETS[@]+"${RESOLVED_TARGETS[@]}"}"; do
            [[ "$p" == "$t" ]] && matched=1 && break
        done
        [[ "$matched" -eq 0 ]] && surviving_profiles+=("$p")
    done

    local is_selective=0
    (( ${#surviving_profiles[@]} > 0 )) && is_selective=1

    print_section "Uninstall Plan"

    local has_network=0
    local has_legacy_container=0 has_legacy_dispatcher=0 has_legacy_config=0
    docker network inspect "$PENTEST_NETWORK" >/dev/null 2>&1 && has_network=1
    if docker container inspect "$LEGACY_CONTAINER_NAME" >/dev/null 2>&1; then
        has_legacy_container=1
    fi
    [[ -f "$LEGACY_DISPATCHER" ]] && has_legacy_dispatcher=1
    [[ -d "$LEGACY_CONFIG_DIR" ]] && has_legacy_config=1

    local eff_iface=""
    if [[ "$has_network" -eq 1 ]]; then
        eff_iface="$(docker network inspect -f '{{index .Options "parent"}}' "$PENTEST_NETWORK" 2>/dev/null || true)"
    fi
    eff_iface="${eff_iface:-${PARENT_IFACE:-$(detect_default_iface)}}"

    tag_plan "Resources targeted for removal:"
    if (( ${#RESOLVED_TARGETS[@]} == 0 )); then
        table_row "Containers" "none found"
    else
        for t in "${RESOLVED_TARGETS[@]}"; do
            load_profile_config "$t"
            local c_exists="not found"
            docker container inspect "$PENTEST_CONTAINER" >/dev/null 2>&1 && c_exists="will stop & remove"
            table_row "Container (${t})" "${PENTEST_CONTAINER} (${c_exists})"
        done
    fi

    if [[ "$is_selective" -eq 1 ]]; then
        table_row "Docker network" "${PENTEST_NETWORK} (${C_GREEN}preserved${C_RESET} — still needed by: ${surviving_profiles[*]})"
    else
        table_row "Docker network" "${PENTEST_NETWORK} ($([[ "$has_network" -eq 1 ]] && printf 'will remove if empty' || printf 'not found'))"
    fi
    table_row "wifi_bridge table" "remove targeted container MAC(s) only (shared table preserved)"

    if [[ "$is_selective" -eq 0 ]] && [[ "$has_legacy_container" -eq 1 || "$has_legacy_dispatcher" -eq 1 || "$has_legacy_config" -eq 1 ]]; then
        local -a legacy_items=()
        [[ "$has_legacy_container" -eq 1 ]] && legacy_items+=("container:${LEGACY_CONTAINER_NAME}")
        [[ "$has_legacy_dispatcher" -eq 1 ]] && legacy_items+=("${LEGACY_DISPATCHER}")
        [[ "$has_legacy_config" -eq 1 ]] && legacy_items+=("${LEGACY_CONFIG_DIR}")
        table_row "Legacy residues" "${C_YELLOW}${legacy_items[*]}${C_RESET} (optional cleanup)"
    fi

    local preserved_summary="Docker image(s), workspace directories, and ${QEMU_DISPATCHER}"
    if [[ "$is_selective" -eq 1 ]]; then
        preserved_summary="sibling profile(s) [${surviving_profiles[*]}], ${PENTEST_NETWORK}, ${CONFIG_FILE}, CLI runtime, and ${QEMU_DISPATCHER}"
    fi
    table_row "Preserved untouched" "$preserved_summary"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '\n'
        tag_info "[DRY-RUN] No containers, networks, MAC entries, or config files were removed."
        return 0
    fi

    printf '\n'
    local confirm_msg="Remove selected container(s) (${RESOLVED_TARGETS[*]:-none})?"
    [[ "$is_selective" -eq 0 && "$has_network" -eq 1 ]] && confirm_msg="Remove container(s) (${RESOLVED_TARGETS[*]:-none}) and network '${PENTEST_NETWORK}'?"
    if ! confirm_menu "$confirm_msg" "N"; then
        tag_info "Uninstall cancelled."
        return 0
    fi

    for t in "${RESOLVED_TARGETS[@]+"${RESOLVED_TARGETS[@]}"}"; do
        load_profile_config "$t"
        local container_mac=""
        if docker container inspect "$PENTEST_CONTAINER" >/dev/null 2>&1; then
            if [[ "$(docker inspect -f '{{.State.Running}}' "$PENTEST_CONTAINER" 2>/dev/null || printf 'false')" == "true" ]]; then
                container_mac="$(docker inspect -f "{{with index .NetworkSettings.Networks \"${PENTEST_NETWORK}\"}}{{.MacAddress}}{{end}}" "$PENTEST_CONTAINER" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
                if [[ -z "$container_mac" ]]; then
                    container_mac="$(docker exec "$PENTEST_CONTAINER" cat /sys/class/net/eth0/address 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
                fi
                # shellcheck disable=SC1090
                source "$PENTEST_SCRIPT"
                _KALIGHOST_INTERNAL_RUNTIME=1 \
                KALIGHOST_PROFILE_FILE="$ACTIVE_PROFILE_FILE" \
                PENTEST_CONTAINER="$PENTEST_CONTAINER" \
                PENTEST_NETWORK="$PENTEST_NETWORK" \
                PENTEST_USER="$PENTEST_USER" \
                PENTEST_WIFI_BRIDGE_SCRIPT="$WIFI_BRIDGE_SCRIPT" \
                    pentest-stop || true
            fi
            run_with_spinner "Removing container ${PENTEST_CONTAINER}" docker rm -f "$PENTEST_CONTAINER"
        fi

        if [[ -n "$container_mac" ]] && is_wireless_iface "$eff_iface"; then
            run_root "$WIFI_BRIDGE_SCRIPT" del-mac "$container_mac" || true
        fi

        if [[ -f "$ACTIVE_PROFILE_FILE" ]]; then
            if confirm_menu "Also remove profile config ${ACTIVE_PROFILE_FILE}?" "N"; then
                rm -f "$ACTIVE_PROFILE_FILE"
                rmdir "$PROFILES_DIR" 2>/dev/null || true
                tag_ok "Removed ${ACTIVE_PROFILE_FILE}"
            else
                tag_info "Kept ${ACTIVE_PROFILE_FILE}"
            fi
        fi
    done

    if [[ "$is_selective" -eq 0 && "$has_network" -eq 1 ]]; then
        local remaining_attached
        remaining_attached="$(docker ps -a --filter "network=${PENTEST_NETWORK}" --format '{{.Names}}' 2>/dev/null || true)"
        if [[ -n "$remaining_attached" ]]; then
            tag_warn "Preserving Docker network '${PENTEST_NETWORK}' because container(s) remain attached: $(printf '%s' "$remaining_attached" | tr '\n' ' ')"
        else
            run_with_spinner "Removing Docker network ${PENTEST_NETWORK}" docker network rm "$PENTEST_NETWORK"
        fi
    fi

    if [[ "$is_selective" -eq 0 && -f "$CONFIG_FILE" ]]; then
        printf '\n'
        if confirm_menu "Also remove global configuration file ${CONFIG_FILE}?" "N"; then
            rm -f "$CONFIG_FILE"
            rmdir "$PROFILES_DIR" 2>/dev/null || true
            rmdir "$CONFIG_DIR" 2>/dev/null || true
            tag_ok "Removed ${CONFIG_FILE}"
        else
            tag_info "Kept ${CONFIG_FILE}"
        fi
    fi

    if [[ "$is_selective" -eq 0 ]] && [[ "$has_legacy_container" -eq 1 || "$has_legacy_dispatcher" -eq 1 || "$has_legacy_config" -eq 1 ]]; then
        printf '\n'
        if confirm_menu "Clean up detected legacy residues (${LEGACY_CONTAINER_NAME} / old dispatcher / old config)?" "N"; then
            if [[ "$has_legacy_container" -eq 1 ]]; then
                run_with_spinner "Removing legacy container ${LEGACY_CONTAINER_NAME}" docker rm -f "$LEGACY_CONTAINER_NAME" || true
            fi
            if [[ "$has_legacy_dispatcher" -eq 1 ]]; then
                run_root rm -f "$LEGACY_DISPATCHER" && tag_ok "Removed legacy dispatcher ${LEGACY_DISPATCHER}"
            fi
            if [[ "$has_legacy_config" -eq 1 ]]; then
                rm -rf "$LEGACY_CONFIG_DIR" && tag_ok "Removed legacy config dir ${LEGACY_CONFIG_DIR}"
            fi
        else
            tag_info "Kept detected legacy residues."
        fi
    fi

    if [[ "$is_selective" -eq 1 ]]; then
        tag_ok "Selective uninstall completed (surviving profiles: ${surviving_profiles[*]}; shared network and wifi_bridge preserved)."
    else
        tag_ok "Uninstall completed (shared wifi_bridge and bridgeqemu preserved)."
    fi
}

# ------------------------------------------------------------------------------
# Argument parsing & dispatch
# ------------------------------------------------------------------------------
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -t|--target|--profile)
                [[ $# -ge 2 ]] || die "$1 requires a target name (e.g. kalighost or ghostrider)."
                TARGET_SELECTOR="$2"
                shift 2
                ;;
            --all)
                TARGET_ALL=1
                shift
                ;;
            --aur-helper)
                [[ $# -ge 2 ]] || die "--aur-helper requires a value (yay, paru, or none)."
                CLI_AUR_HELPER="$2"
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
            --verbose|-v)
                VERBOSE=1
                shift
                ;;
            --no-color)
                NO_COLOR_FLAG=1
                shift
                ;;
            -h|--help)
                if [[ -z "$SUBCMD" ]]; then
                    usage
                    exit 0
                fi
                SUBCMD_ARGS+=("$1")
                shift
                ;;
            setup|start|stop|restart|renew|usb|status|prune-macs|uninstall)
                if [[ -z "$SUBCMD" ]]; then
                    SUBCMD="$1"
                else
                    SUBCMD_ARGS+=("$1")
                fi
                shift
                ;;
            *)
                SUBCMD_ARGS+=("$1")
                shift
                ;;
        esac
    done

    SUBCMD="${SUBCMD:-setup}"
}

main() {
    parse_args "$@"
    init_colors
    load_config

    case "$SUBCMD" in
        setup)      cmd_setup ;;
        start)      cmd_start ;;
        stop)       cmd_stop ;;
        restart)    cmd_restart ;;
        renew)      cmd_renew ;;
        usb)        cmd_usb ;;
        status)     cmd_status ;;
        prune-macs) cmd_prune_macs ;;
        uninstall)  cmd_uninstall ;;
        *)
            die "Unknown command: ${SUBCMD}. Run './kalighost.sh --help' for usage."
            ;;
    esac
}

main "$@"
