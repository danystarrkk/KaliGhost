#!/usr/bin/env bash
set -euo pipefail

# Durable regression test suite for KaliGhost dual-profile coexistence
# (kalighost + ghostrider), legacy config migration, X11 xhost sibling guard,
# multi-container network recreation, OCI label mismatch detection, and USB
# cross-container ownership isolation.
#
# Runs completely isolated in a mktemp -d directory using mock binaries; never
# touches the host Docker daemon, nftables, or ~/.config/kalighost.

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT
export HOME="${TMP_ROOT}/home"
mkdir -p "$HOME"

unset PENTEST_CONTAINER PENTEST_IMAGE PENTEST_HOSTNAME PENTEST_USER \
      USER_SHELL WORKSPACE_DIR PENTEST_NETWORK PENTEST_WIFI_BRIDGE_SCRIPT \
      PARENT_IFACE BASE_DISTRO AUR_HELPER KALIGHOST_PROFILE KALIGHOST_PROFILE_FILE

pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }

assert_contains() {
    local haystack="$1" needle="$2" label="$3"
    if ! printf '%s\n' "$haystack" | grep -Fq "$needle"; then
        printf '[FAIL] %s: expected output to contain %q\n--- OUTPUT ---\n%s\n' "$label" "$needle" "$haystack" >&2
        exit 1
    fi
}

# ------------------------------------------------------------------------------
# Static syntax & shellcheck
# ------------------------------------------------------------------------------
bash -n "${REPO_DIR}/kalighost.sh" \
        "${REPO_DIR}/scripts/init.sh" \
        "${REPO_DIR}/scripts/pentest.sh" \
        "${REPO_DIR}/scripts/usb-passthrough.sh" \
        "${REPO_DIR}/scripts/wifi-bridge.sh" \
        "${REPO_DIR}/tests/verify_multicontainer.sh"
sh -n "${REPO_DIR}/scripts/pentest-posix.sh"
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck "${REPO_DIR}/kalighost.sh" \
               "${REPO_DIR}/scripts/init.sh" \
               "${REPO_DIR}/scripts/pentest.sh" \
               "${REPO_DIR}/scripts/usb-passthrough.sh" \
               "${REPO_DIR}/scripts/wifi-bridge.sh" \
               "${REPO_DIR}/tests/verify_multicontainer.sh"
fi
pass "Static bash -n / sh -n / shellcheck"

# ------------------------------------------------------------------------------
# Shared mock binary harness
# ------------------------------------------------------------------------------
MOCK_BIN="${TMP_ROOT}/bin"
mkdir -p "$MOCK_BIN"

cat > "${MOCK_BIN}/ip" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *"route show default"*)
        printf 'default via 192.168.1.1 dev eth0 proto dhcp\n'
        ;;
    *"-o addr show dev"*)
        printf '2: eth0    inet 192.168.1.10/24 brd 192.168.1.255 scope global eth0\n'
        ;;
    *"-o link show"*)
        printf '2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq_codel state UP mode DEFAULT group default qlen 1000\    link/ether 00:11:22:33:44:55 brd ff:ff:ff:ff:ff:ff\n'
        ;;
    *"link show dev"*)
        printf '2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 state UP\n'
        ;;
esac
exit 0
EOF
chmod +x "${MOCK_BIN}/ip"

cat > "${MOCK_BIN}/xhost" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${MOCK_XHOST_LOG}"
exit 0
EOF
chmod +x "${MOCK_BIN}/xhost"

cat > "${MOCK_BIN}/sudo" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "${MOCK_BIN}/sudo"

cat > "${MOCK_BIN}/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ -n "${MOCK_DOCKER_LOG:-}" ]] && printf '%s\n' "$*" >> "${MOCK_DOCKER_LOG}"
state_file="${MOCK_DOCKER_STATE}"
img_file="${MOCK_DOCKER_IMAGES:-/dev/null}"

case "$1" in
    info) exit 0 ;;
    build) exit 0 ;;
    create) exit 0 ;;
    rm|start|stop) exit 0 ;;
    container)
        if [[ "$2" == "inspect" ]]; then
            grep -Eq "^${3}:" "$state_file" && exit 0 || exit 1
        fi
        ;;
    image)
        if [[ "$2" == "inspect" ]]; then
            if [[ "$3" == "-f" ]]; then
                fmt="$4"
                img="$5"
                line="$(grep -E "^${img}:" "$img_file" 2>/dev/null | head -n1 || true)"
                [[ -n "$line" ]] || exit 1
                d="$(printf '%s' "$line" | cut -d: -f2)"
                a="$(printf '%s' "$line" | cut -d: -f3)"
                case "$fmt" in
                    *org.kalighost.distro*) printf '%s\n' "$d" ;;
                    *org.kalighost.aur_helper*) printf '%s\n' "$a" ;;
                    *) printf '\n' ;;
                esac
                exit 0
            else
                grep -Eq "^${3}:" "$img_file" 2>/dev/null && exit 0 || exit 1
            fi
        fi
        ;;
    network)
        case "$2" in
            inspect)
                if [[ "$3" == "-f" ]]; then
                    fmt="$4"
                    net="$5"
                    [[ "$net" == "kalighost-macvlan" ]] || exit 1
                    case "$fmt" in
                        *parent*) printf 'eth0\n' ;;
                        *IPAM.Driver*) printf 'null\n' ;;
                        *) printf '\n' ;;
                    esac
                    exit 0
                fi
                [[ "$3" == "kalighost-macvlan" ]] && exit 0 || exit 1
                ;;
            ls) exit 0 ;;
            disconnect|connect|rm|create) exit 0 ;;
        esac
        ;;
    ps)
        if printf '%s\n' "$*" | grep -Fq -- "-a"; then
            awk -F: 'NF>=2 {print $1}' "$state_file"
        else
            awk -F: '$2=="true" {print $1}' "$state_file"
        fi
        exit 0
        ;;
    inspect)
        fmt="$3"
        name="$4"
        line="$(grep -E "^${name}:" "$state_file" 2>/dev/null | head -n1 || true)"
        [[ -n "$line" ]] || exit 1
        st="$(printf '%s' "$line" | cut -d: -f2)"
        distro="$(printf '%s' "$line" | cut -d: -f3)"
        case "$fmt" in
            *State.Running*) printf '%s\n' "$st" ;;
            *State.Pid*) printf '4242\n' ;;
            *org.kalighost.distro*) printf '%s\n' "$distro" ;;
            *SecurityOpt*) printf '[label=disable]\n' ;;
            *DeviceCgroupRules*) printf 'c 188:* rmw c 166:* rmw c 189:* rmw\n' ;;
            *Privileged*) printf 'false\n' ;;
            *) printf '\n' ;;
        esac
        exit 0
        ;;
    exec)
        shift
        [[ "${1:-}" == "-u" ]] && shift 2
        cname="$1"; shift
        cmd_str="$*"
        if [[ "$cname" == "ghostrider" ]]; then
            case "$cmd_str" in
                *"/sys/class/net/"*)
                    printf 'wlan1 phy1\n'
                    exit 0
                    ;;
                *"cat /run/kalighost-usb-attached"*)
                    printf 'serial|/dev/ttyUSB0|188:0|CP2102 UART\n'
                    printf 'usb|/dev/bus/usb/001/004|189:3|HackRF One\n'
                    exit 0
                    ;;
                *"test -c /dev/ttyUSB0"*|*"test -c /dev/bus/usb/001/004"*)
                    exit 0
                    ;;
            esac
        fi
        exit 1
        ;;
esac
exit 0
EOF
chmod +x "${MOCK_BIN}/docker"

# ------------------------------------------------------------------------------
# Probe 1 (S4 / pentest.sh): Zero env leak on source + xhost sibling guard
# ------------------------------------------------------------------------------
P1_HOME="${TMP_ROOT}/p1_home"
mkdir -p "$P1_HOME"
env -i PATH="$PATH" HOME="$P1_HOME" bash -c "
    set -euo pipefail
    source '${REPO_DIR}/scripts/pentest.sh'
    if env | grep -q '^PENTEST_'; then
        echo 'LEAKED PENTEST_* VARS' >&2
        exit 1
    fi
"
if command -v zsh >/dev/null 2>&1; then
    env -i PATH="$PATH" HOME="$P1_HOME" zsh -c "
        source '${REPO_DIR}/scripts/pentest.sh'
        if env | grep -q '^PENTEST_'; then
            echo 'LEAKED PENTEST_* VARS IN ZSH' >&2
            exit 1
        fi
    "
fi

# Verify xhost is preserved when sibling container is running, revoked when none remain
P1_STATE="${TMP_ROOT}/p1_state"
P1_XHOST="${TMP_ROOT}/p1_xhost.log"
printf 'kalighost:true:kali\nghostrider:true:arch\n' > "$P1_STATE"
: > "$P1_XHOST"
PATH="${MOCK_BIN}:${PATH}" MOCK_DOCKER_STATE="$P1_STATE" MOCK_XHOST_LOG="$P1_XHOST" \
    bash -c "
        set -euo pipefail
        source '${REPO_DIR}/scripts/pentest.sh'
        _KALIGHOST_INTERNAL_RUNTIME=1 PENTEST_CONTAINER=kalighost PENTEST_NETWORK=kalighost-macvlan \
            pentest-stop >/dev/null
    "
if grep -q -- '-local:' "$P1_XHOST"; then
    fail "Probe 1: xhost was revoked while sibling ghostrider was still running"
fi

printf 'kalighost:true:kali\nghostrider:false:arch\n' > "$P1_STATE"
: > "$P1_XHOST"
PATH="${MOCK_BIN}:${PATH}" MOCK_DOCKER_STATE="$P1_STATE" MOCK_XHOST_LOG="$P1_XHOST" \
    bash -c "
        set -euo pipefail
        source '${REPO_DIR}/scripts/pentest.sh'
        _KALIGHOST_INTERNAL_RUNTIME=1 PENTEST_CONTAINER=kalighost PENTEST_NETWORK=kalighost-macvlan \
            pentest-stop >/dev/null
    "
grep -Fq -- '-local:docker' "$P1_XHOST" || fail "Probe 1: xhost -local:docker not revoked when last container stopped"
pass "Probe 1: pentest.sh zero env leak (bash/zsh) + xhost sibling guard"

# ------------------------------------------------------------------------------
# Probe 2 (S3 / B1 & B5): Legacy flat env custom container + non-destructive migration
# ------------------------------------------------------------------------------
P2_CFG="${TMP_ROOT}/p2_cfg"
P2_STATE="${TMP_ROOT}/p2_state"
P2_BIN="${TMP_ROOT}/p2_local_bin"
P2_DATA="${TMP_ROOT}/p2_local_data"
P2_IMG="${TMP_ROOT}/p2_images"
mkdir -p "$P2_CFG" "$P2_BIN" "$P2_DATA"
cat > "${P2_CFG}/env" <<'EOF'
PENTEST_USER="alice"
USER_SHELL="/bin/bash"
PENTEST_CONTAINER="mykali"
PENTEST_HOSTNAME="mykali"
PENTEST_NETWORK="kalighost-macvlan"
PENTEST_IMAGE="mykali"
WORKSPACE_DIR="/tmp/alice-ws"
PARENT_IFACE="eth0"
EOF
printf 'mykali:false:kali\nghostrider:false:arch\n' > "$P2_STATE"
printf 'ghostrider:arch:yay\n' > "$P2_IMG"

out_p2_start="$(
    PATH="${MOCK_BIN}:${PATH}" MOCK_DOCKER_STATE="$P2_STATE" \
    KALIGHOST_CONFIG_DIR="$P2_CFG" KALIGHOST_CONFIG_FILE="${P2_CFG}/env" \
    "${REPO_DIR}/kalighost.sh" --dry-run --no-color start mykali 2>&1
)"
assert_contains "$out_p2_start" "user: alice" "Probe 2 (B5 custom legacy container)"

out_p2_status="$(
    PATH="${MOCK_BIN}:${PATH}" MOCK_DOCKER_STATE="$P2_STATE" \
    KALIGHOST_CONFIG_DIR="$P2_CFG" KALIGHOST_CONFIG_FILE="${P2_CFG}/env" \
    "${REPO_DIR}/kalighost.sh" --no-color status mykali 2>&1
)"
assert_contains "$out_p2_status" "alice / /bin/bash" "Probe 2 (B5 status preserves alice/bash)"
assert_contains "$out_p2_status" "/tmp/alice-ws" "Probe 2 (B5 status preserves WORKSPACE_DIR)"

# Now run setup --target ghostrider --yes and assert legacy 'mykali' is migrated, NOT wiped!
out_p2_setup=""
if ! out_p2_setup="$(
    PATH="${MOCK_BIN}:${PATH}" MOCK_DOCKER_STATE="$P2_STATE" MOCK_DOCKER_IMAGES="$P2_IMG" \
    KALIGHOST_CONFIG_DIR="$P2_CFG" KALIGHOST_CONFIG_FILE="${P2_CFG}/env" \
    KALIGHOST_BIN_DIR="$P2_BIN" KALIGHOST_DATA_DIR="$P2_DATA" \
        "${REPO_DIR}/kalighost.sh" --no-color --yes --target ghostrider setup </dev/null 2>&1
)"; then
    printf '%s\n' "$out_p2_setup" >&2
    fail "Probe 2 (B1): setup --target ghostrider --yes exited non-zero"
fi

[[ -f "${P2_CFG}/profiles/mykali.env" ]] || fail "Probe 2 (B1): legacy profile mykali.env was NOT migrated before rewriting global env"
grep -Fq 'PENTEST_USER="alice"' "${P2_CFG}/profiles/mykali.env" || fail "Probe 2 (B1): migrated mykali.env lost PENTEST_USER=alice"
grep -Fq 'WORKSPACE_DIR="/tmp/alice-ws"' "${P2_CFG}/profiles/mykali.env" || fail "Probe 2 (B1): migrated mykali.env lost WORKSPACE_DIR"
[[ -f "${P2_CFG}/profiles/ghostrider.env" ]] || fail "Probe 2 (B1): ghostrider.env not created"
pass "Probe 2: legacy custom flat env preserved & migrated without data loss (B1, B5)"

# ------------------------------------------------------------------------------
# Probe 3 (S3 / B2 & B3): setup positional target + reject --all on start/usb
# ------------------------------------------------------------------------------
P3_CFG="${TMP_ROOT}/p3_cfg"
P3_STATE="${TMP_ROOT}/p3_state"
mkdir -p "$P3_CFG"
printf 'kalighost:false:kali\nghostrider:false:arch\n' > "$P3_STATE"

out_p3_setup="$(
    PATH="${MOCK_BIN}:${PATH}" MOCK_DOCKER_STATE="$P3_STATE" \
    KALIGHOST_CONFIG_DIR="$P3_CFG" KALIGHOST_CONFIG_FILE="${P3_CFG}/env" \
    "${REPO_DIR}/kalighost.sh" setup ghostrider --dry-run --no-color 2>&1
)"
assert_contains "$out_p3_setup" "Arch Linux + BlackArch" "Probe 3 (B2 positional setup ghostrider)"
assert_contains "$out_p3_setup" "Container (ghostrider)" "Probe 3 (B2 init preview targets ghostrider)"

if PATH="${MOCK_BIN}:${PATH}" MOCK_DOCKER_STATE="$P3_STATE" \
   KALIGHOST_CONFIG_DIR="$P3_CFG" KALIGHOST_CONFIG_FILE="${P3_CFG}/env" \
   "${REPO_DIR}/kalighost.sh" start --all --dry-run --no-color </dev/null >/dev/null 2>&1; then
    fail "Probe 3 (B3): start --all should have exited non-zero"
fi

if PATH="${MOCK_BIN}:${PATH}" MOCK_DOCKER_STATE="$P3_STATE" \
   KALIGHOST_CONFIG_DIR="$P3_CFG" KALIGHOST_CONFIG_FILE="${P3_CFG}/env" \
   "${REPO_DIR}/kalighost.sh" usb --all --dry-run --no-color </dev/null >/dev/null 2>&1; then
    fail "Probe 3 (B3): usb --all should have exited non-zero"
fi
pass "Probe 3: setup positional target + reject --all on single-target commands (B2, B3)"

# ------------------------------------------------------------------------------
# Probe 4 (S2 & S4 / B4): setup --aur-helper change triggers rebuild in --dry-run & --yes
# ------------------------------------------------------------------------------
P4_CFG="${TMP_ROOT}/p4_cfg"
P4_STATE="${TMP_ROOT}/p4_state"
P4_IMG="${TMP_ROOT}/p4_images"
P4_LOG="${TMP_ROOT}/p4_docker.log"
P4_BIN="${TMP_ROOT}/p4_bin"
P4_DATA="${TMP_ROOT}/p4_data"
mkdir -p "$P4_CFG" "$P4_BIN" "$P4_DATA"
printf 'ghostrider:false:arch\n' > "$P4_STATE"
printf 'ghostrider:arch:paru\n' > "$P4_IMG"
: > "$P4_LOG"

out_p4_dry="$(
    PATH="${MOCK_BIN}:${PATH}" MOCK_DOCKER_STATE="$P4_STATE" MOCK_DOCKER_IMAGES="$P4_IMG" \
    KALIGHOST_CONFIG_DIR="$P4_CFG" KALIGHOST_CONFIG_FILE="${P4_CFG}/env" \
    "${REPO_DIR}/kalighost.sh" --dry-run --no-color --target ghostrider --aur-helper yay setup 2>&1
)"
assert_contains "$out_p4_dry" "scheduling rebuild" "Probe 4 (B4 dry-run detects AUR label mismatch)"
assert_contains "$out_p4_dry" "ghostrider (rebuild)" "Probe 4 (B4 dry-run plan shows rebuild)"

out_p4_run=""
if ! out_p4_run="$(
    PATH="${MOCK_BIN}:${PATH}" MOCK_DOCKER_STATE="$P4_STATE" MOCK_DOCKER_IMAGES="$P4_IMG" MOCK_DOCKER_LOG="$P4_LOG" \
    KALIGHOST_CONFIG_DIR="$P4_CFG" KALIGHOST_CONFIG_FILE="${P4_CFG}/env" \
    KALIGHOST_BIN_DIR="$P4_BIN" KALIGHOST_DATA_DIR="$P4_DATA" \
        "${REPO_DIR}/kalighost.sh" --yes --no-color --target ghostrider --aur-helper yay setup </dev/null 2>&1
)"; then
    printf '%s\n' "$out_p4_run" >&2
    fail "Probe 4 (B4): setup --yes exited non-zero"
fi

grep -Eq '^build .*Dockerfile\.arch.*AUR_HELPER=yay' "$P4_LOG" || fail "Probe 4 (B4): docker build was NOT invoked on --aur-helper change under --yes"
pass "Probe 4: OCI AUR label mismatch triggers rebuild in both --dry-run and --yes (B4)"

# ------------------------------------------------------------------------------
# Probe 5 (S4 / B6 & --recreate-network): init.sh --distro arch ignores legacy Kali flat env
# ------------------------------------------------------------------------------
P5_CFG="${TMP_ROOT}/p5_cfg"
P5_STATE="${TMP_ROOT}/p5_state"
P5_IMG="${TMP_ROOT}/p5_images"
P5_LOG="${TMP_ROOT}/p5_docker.log"
mkdir -p "$P5_CFG"
cat > "${P5_CFG}/env" <<'EOF'
PENTEST_USER="kaliuser"
PENTEST_CONTAINER="kalighost"
PENTEST_HOSTNAME="kalighost"
PENTEST_IMAGE="kalighost"
PENTEST_NETWORK="kalighost-macvlan"
PARENT_IFACE="eth0"
EOF
printf 'kalighost:true:kali\nghostrider:true:arch\n' > "$P5_STATE"
printf 'kalighost:kali:none\nghostrider:arch:yay\n' > "$P5_IMG"
: > "$P5_LOG"

out_p5_arch="$(
    PATH="${MOCK_BIN}:${PATH}" MOCK_DOCKER_STATE="$P5_STATE" MOCK_DOCKER_IMAGES="$P5_IMG" \
    KALIGHOST_CONFIG_DIR="$P5_CFG" KALIGHOST_CONFIG_FILE="${P5_CFG}/env" \
    "${REPO_DIR}/scripts/init.sh" --distro arch --dry-run 2>&1
)"
assert_contains "$out_p5_arch" "Image (ghostrider)" "Probe 5 (B6 init.sh --distro arch targets ghostrider image)"
assert_contains "$out_p5_arch" "Container (ghostrider)" "Probe 5 (B6 init.sh --distro arch targets ghostrider container)"

# Multi-container --recreate-network disconnects and reconnects BOTH containers
PATH="${MOCK_BIN}:${PATH}" MOCK_DOCKER_STATE="$P5_STATE" MOCK_DOCKER_IMAGES="$P5_IMG" MOCK_DOCKER_LOG="$P5_LOG" \
KALIGHOST_CONFIG_DIR="$P5_CFG" KALIGHOST_CONFIG_FILE="${P5_CFG}/env" \
    "${REPO_DIR}/scripts/init.sh" --distro arch --recreate-network --yes >/dev/null 2>&1

grep -Fq "network disconnect kalighost-macvlan kalighost" "$P5_LOG" || fail "Probe 5: kalighost not disconnected on --recreate-network"
grep -Fq "network disconnect kalighost-macvlan ghostrider" "$P5_LOG" || fail "Probe 5: ghostrider not disconnected on --recreate-network"
grep -Fq "network connect kalighost-macvlan kalighost" "$P5_LOG" || fail "Probe 5: kalighost not reconnected on --recreate-network"
grep -Fq "network connect kalighost-macvlan ghostrider" "$P5_LOG" || fail "Probe 5: ghostrider not reconnected on --recreate-network"
pass "Probe 5: init.sh --distro arch immune to legacy Kali flat env + multi-container --recreate-network (B6)"

# ------------------------------------------------------------------------------
# Probe 6 (S4 / usb-passthrough.sh): Sibling Wi-Fi PHY & serial/USB ownership
# ------------------------------------------------------------------------------
P6_CFG="${TMP_ROOT}/p6_cfg"
P6_STATE="${TMP_ROOT}/p6_state"
mkdir -p "$P6_CFG"
printf 'kalighost:true:kali\nghostrider:true:arch\n' > "$P6_STATE"

out_p6_usb="$(
    PATH="${MOCK_BIN}:${PATH}" MOCK_DOCKER_STATE="$P6_STATE" \
    KALIGHOST_CONFIG_DIR="$P6_CFG" KALIGHOST_CONFIG_FILE="${P6_CFG}/env" \
    PENTEST_CONTAINER="kalighost" KALIGHOST_MANAGED_CONTAINERS="kalighost,ghostrider" \
    "${REPO_DIR}/scripts/usb-passthrough.sh" --list --no-color 2>&1
)"
assert_contains "$out_p6_usb" "Attached Inside Sibling Container(s)" "Probe 6 (USB sibling section)"
assert_contains "$out_p6_usb" "owned by ghostrider" "Probe 6 (USB sibling Wi-Fi/serial/USB badge)"
assert_contains "$out_p6_usb" "/dev/ttyUSB0" "Probe 6 (USB sibling serial visible)"
assert_contains "$out_p6_usb" "/dev/bus/usb/001/004" "Probe 6 (USB sibling raw USB visible)"
pass "Probe 6: usb-passthrough.sh surfaces sibling Wi-Fi PHY & char node ownership"

printf '\nALL_REGRESSION_PROBES_PASSED\n'
