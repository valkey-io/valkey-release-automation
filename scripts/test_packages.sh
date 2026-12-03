#!/usr/bin/env bash
# test_packages.sh — Automated test suite for Valkey packages
#
# Usage: bash scripts/test_packages.sh --pkg-dir=/path/to/debs_rpms_or_apks [--version=X.Y.Z]
#
# Supports both upstream (valkey-*) and Percona (percona-valkey-*) packages.
# Auto-detects OS (Debian, RHEL/SUSE or Alpine), installs all packages from a
# directory, runs validation tests, removes packages, and verifies clean
# removal. Service tests use systemd when it is PID 1, or OpenRC on Alpine
# when the container has been prepared for it (see has_openrc).

set -euo pipefail

###############################################################################
# Constants & globals
###############################################################################
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
PKG_DIR=""
OS_FAMILY=""  # "deb", "rpm" or "apk"
EXPECTED_VERSION=""
START_TIME=""
FAILED_TESTS=()
SKIPPED_TESTS=()
INSTALLED_PKGS=()
PKG_PREFIX=""  # "valkey" or "percona-valkey", auto-detected
VALKEY_BINS=(valkey-server valkey-cli valkey-benchmark valkey-check-aof valkey-check-rdb valkey-sentinel)
REDIS_BINS=(redis-server redis-cli redis-benchmark redis-check-aof redis-check-rdb redis-sentinel)

if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[0;33m'
    CYAN='\033[0;36m'
    BOLD='\033[1m'
    RESET='\033[0m'
else
    RED=''
    GREEN=''
    YELLOW=''
    CYAN=''
    BOLD=''
    RESET=''
fi

###############################################################################
# Utility functions
###############################################################################
pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf "  ${GREEN}PASS${RESET} %s\n" "$1"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    FAILED_TESTS+=("$1")
    printf "  ${RED}FAIL${RESET} %s\n" "$1"
}

skip() {
    SKIP_COUNT=$((SKIP_COUNT + 1))
    SKIPPED_TESTS+=("$1")
    printf "  ${YELLOW}SKIP${RESET} %s\n" "$1"
}

section_header() {
    printf "\n${CYAN}${BOLD}=== %s ===${RESET}\n" "$1"
}

###############################################################################
# Assertion helpers
###############################################################################
assert_file_exists() {
    local path="$1" label="${2:-$1}"
    if [[ -f "$path" ]]; then
        pass "$label exists"
    else
        fail "$label exists (not found: $path)"
    fi
}

assert_file_not_exists() {
    local path="$1" label="${2:-$1}"
    if [[ ! -e "$path" ]]; then
        pass "$label removed"
    else
        fail "$label removed (still exists: $path)"
    fi
}

assert_dir_exists() {
    local path="$1" label="${2:-$1}"
    if [[ -d "$path" ]]; then
        pass "$label exists"
    else
        fail "$label exists (not found: $path)"
    fi
}

assert_dir_not_exists() {
    local path="$1" label="${2:-$1}"
    if [[ ! -d "$path" ]]; then
        pass "$label removed"
    else
        fail "$label removed (still exists: $path)"
    fi
}

assert_executable() {
    local path="$1" label="${2:-$1}"
    if [[ -x "$path" ]]; then
        pass "$label is executable"
    else
        fail "$label is executable (not executable or missing: $path)"
    fi
}

assert_symlink() {
    local path="$1" label="${2:-$1}"
    if [[ -L "$path" ]]; then
        pass "$label is a symlink"
    elif [[ -f "$path" ]]; then
        # Some packaging may install actual files instead of symlinks
        pass "$label exists (regular file, not symlink)"
    else
        fail "$label is a symlink (not found: $path)"
    fi
}

assert_owner() {
    local path="$1" expected_owner="$2" label="${3:-$1}"
    if [[ ! -e "$path" ]]; then
        fail "$label owner is $expected_owner (path not found: $path)"
        return
    fi
    local actual_owner
    actual_owner="$(stat -c '%U:%G' "$path")"
    if [[ "$actual_owner" == "$expected_owner" ]]; then
        pass "$label owner is $expected_owner"
    else
        fail "$label owner is $expected_owner (got: $actual_owner)"
    fi
}

assert_perms() {
    local path="$1" expected_mode="$2" label="${3:-$1}"
    if [[ ! -e "$path" ]]; then
        fail "$label mode is $expected_mode (path not found: $path)"
        return
    fi
    local actual_mode
    actual_mode="$(stat -c '%a' "$path")"
    if [[ "$actual_mode" == "$expected_mode" ]]; then
        pass "$label mode is $expected_mode"
    else
        fail "$label mode is $expected_mode (got: $actual_mode)"
    fi
}

assert_command_succeeds() {
    local label="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        pass "$label"
    else
        fail "$label (command failed: $*)"
    fi
}

assert_systemd_property() {
    local service="$1" property="$2" expected="$3" label="${4:-}"
    [[ -z "$label" ]] && label="$service $property=$expected"
    local actual
    actual="$(systemctl show "$service" --property="$property" --value 2>/dev/null)" || true
    if [[ "$actual" == "$expected" ]]; then
        pass "$label"
    else
        fail "$label (got: $actual)"
    fi
}

###############################################################################
# Systemd helpers
###############################################################################
has_systemd() {
    # Check if systemd is PID 1
    [[ "$(cat /proc/1/comm 2>/dev/null)" == "systemd" ]]
}

wait_for_service() {
    local service_name="$1" timeout="${2:-15}"
    local elapsed=0
    while [[ $elapsed -lt $timeout ]]; do
        if systemctl is-active --quiet "$service_name" 2>/dev/null; then
            return 0
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    return 1
}

# Records a SKIP and returns 1 when systemd is unavailable.
require_systemd() {
    if has_systemd; then
        return 0
    fi
    skip "systemd not available - skipping $1"
    return 1
}

server_service_name() {
    if [[ "$OS_FAMILY" == "deb" ]]; then echo "valkey-server"; else echo "valkey@default"; fi
}

sentinel_service_name() {
    if [[ "$OS_FAMILY" == "deb" ]]; then echo "valkey-sentinel"; else echo "valkey-sentinel@default"; fi
}

###############################################################################
# OpenRC helpers (Alpine)
###############################################################################
# OpenRC services can be driven inside a container only after the container
# has been prepared: an init that reaps zombies (docker run --init),
# /run/openrc/softlevel, and rc_sys="docker" / rc_cgroup_mode="none" in
# /etc/rc.conf. packages.yml and test_in_docker.sh do that.
has_openrc() {
    [[ -x /sbin/openrc-run && -f /run/openrc/softlevel ]]
}

# Records a SKIP and returns 1 when OpenRC is unavailable.
require_openrc() {
    if has_openrc; then
        return 0
    fi
    skip "OpenRC not prepared - skipping $1"
    return 1
}

# PID written by valkey-server itself, so it is the server, not the
# supervise-daemon wrapper.
server_pid() {
    cat "${1:-/run/valkey/default.pid}" 2>/dev/null || true
}

# Waits until the server pidfile names a live process.
wait_for_server_pid() {
    local pidfile="$1" timeout="${2:-15}" elapsed=0 pid
    while [[ $elapsed -lt $timeout ]]; do
        pid="$(server_pid "$pidfile")"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    return 1
}

###############################################################################
# OS detection
###############################################################################
detect_os() {
    if [[ -f /etc/alpine-release ]]; then
        OS_FAMILY="apk"
    elif [[ -f /etc/debian_version ]]; then
        OS_FAMILY="deb"
    elif [[ -f /etc/redhat-release ]] || [[ -f /etc/centos-release ]] || [[ -f /etc/rocky-release ]] || [[ -f /etc/almalinux-release ]]; then
        OS_FAMILY="rpm"
    elif [[ -f /etc/SuSE-release ]] || grep -qi suse /etc/os-release 2>/dev/null; then
        OS_FAMILY="rpm"
    elif command -v rpm &>/dev/null && (command -v dnf &>/dev/null || command -v yum &>/dev/null || command -v zypper &>/dev/null); then
        OS_FAMILY="rpm"
    elif command -v dpkg &>/dev/null && command -v apt-get &>/dev/null; then
        OS_FAMILY="deb"
    else
        echo "ERROR: Cannot detect OS family (neither Debian nor RHEL based nor SUSE nor Alpine)" >&2
        exit 1
    fi
    echo "Detected OS family: $OS_FAMILY"
}

###############################################################################
# Package prefix detection
###############################################################################
detect_pkg_prefix() {
    # Check what packages exist in the directory
    local has_percona=false has_upstream=false

    for f in "$PKG_DIR"/*.deb "$PKG_DIR"/*.rpm "$PKG_DIR"/*.apk; do
        [[ -f "$f" ]] || continue
        local base
        base="$(basename "$f")"
        if [[ "$base" == percona-valkey* ]]; then
            has_percona=true
        elif [[ "$base" == valkey-* || "$base" == valkey_* ]]; then
            has_upstream=true
        fi
    done

    if $has_percona; then
        PKG_PREFIX="percona-valkey"
    elif $has_upstream; then
        PKG_PREFIX="valkey"
    else
        echo "ERROR: No valkey packages (valkey-* or percona-valkey-*) found in $PKG_DIR" >&2
        exit 1
    fi
    echo "Detected package prefix: $PKG_PREFIX"
}

###############################################################################
# Package install/remove
###############################################################################
install_packages_deb() {
    section_header "Installing .deb packages"
    # Fix any broken deps first
    apt-get update -qq
    apt-get install -f -y -qq

    local debs=()
    for f in "$PKG_DIR"/${PKG_PREFIX}*.deb; do
        [[ -f "$f" ]] || continue
        debs+=("$f")
    done

    if [[ ${#debs[@]} -eq 0 ]]; then
        echo "ERROR: No ${PKG_PREFIX}*.deb files found in $PKG_DIR" >&2
        exit 1
    fi

    echo "Installing ${#debs[@]} package(s)..."
    apt-get install -y "${debs[@]}" 2>&1 || {
        echo "Install failed, attempting with --fix-broken..."
        apt-get install -y --fix-broken "${debs[@]}" 2>&1
    }
    # Capture installed package names and versions
    while IFS= read -r line; do
        INSTALLED_PKGS+=("$line")
    done < <(dpkg -l "${PKG_PREFIX}*" 2>/dev/null | awk '/^ii/ {printf "%s %s %s\n", $2, $3, $4}')
    echo "Installation complete."
}

install_packages_rpm() {
    section_header "Installing .rpm packages"

    local rpms=()
    for f in "$PKG_DIR"/${PKG_PREFIX}*.rpm; do
        [[ -f "$f" ]] || continue
        # Skip source RPMs and debuginfo
        [[ "$f" == *.src.rpm ]] && continue
        [[ "$f" == *debuginfo* ]] && continue
        [[ "$f" == *debugsource* ]] && continue
        rpms+=("$f")
    done

    if [[ ${#rpms[@]} -eq 0 ]]; then
        echo "ERROR: No ${PKG_PREFIX}*.rpm files found in $PKG_DIR" >&2
        exit 1
    fi

    echo "Installing ${#rpms[@]} package(s)..."
    if command -v zypper &>/dev/null; then
        zypper -n install --allow-unsigned-rpm "${rpms[@]}" 2>&1
    elif command -v dnf5 &>/dev/null; then
        dnf5 install -y "${rpms[@]}" 2>&1
    elif command -v dnf &>/dev/null; then
        dnf install -y "${rpms[@]}" 2>&1
    else
        yum localinstall -y "${rpms[@]}" 2>&1
    fi
    # Capture installed package names and versions
    while IFS= read -r line; do
        [[ -n "$line" ]] && INSTALLED_PKGS+=("$line")
    done < <(rpm -qa "${PKG_PREFIX}*" --qf '%{NAME} %{EPOCH}:%{VERSION}-%{RELEASE} %{ARCH}\n' 2>/dev/null)
    echo "Installation complete."
}

install_packages_apk() {
    section_header "Installing .apk packages"

    local apks=()
    for f in "$PKG_DIR"/${PKG_PREFIX}*.apk; do
        [[ -f "$f" ]] || continue
        apks+=("$f")
    done

    if [[ ${#apks[@]} -eq 0 ]]; then
        echo "ERROR: No ${PKG_PREFIX}*.apk files found in $PKG_DIR" >&2
        exit 1
    fi

    # The packages carry the build job's throwaway signature; repository
    # trust is exercised separately against a signed index.
    echo "Installing ${#apks[@]} package(s)..."
    apk add --allow-untrusted "${apks[@]}" 2>&1
    while IFS= read -r line; do
        [[ -n "$line" ]] && INSTALLED_PKGS+=("$line")
    done < <(apk info -v 2>/dev/null | grep "^${PKG_PREFIX}-" | sort)
    echo "Installation complete."
}

remove_packages_deb() {
    section_header "Removing .deb packages"
    local pkgs
    pkgs="$(dpkg -l "${PKG_PREFIX}*" 2>/dev/null | awk '/^ii/ {print $2}' || true)"
    if [[ -n "$pkgs" ]]; then
        echo "Purging: $pkgs"
        # shellcheck disable=SC2086
        apt-get purge -y $pkgs 2>&1
        apt-get autoremove -y 2>&1
    else
        echo "No ${PKG_PREFIX} packages found to remove."
    fi
    echo "Removal complete."
}

remove_packages_rpm() {
    section_header "Removing .rpm packages"
    local pkgs
    pkgs="$(rpm -qa "${PKG_PREFIX}*" 2>/dev/null || true)"
    if [[ -n "$pkgs" ]]; then
        echo "Removing: $pkgs"
        # shellcheck disable=SC2086
        if command -v zypper &>/dev/null; then
            zypper -n remove $pkgs 2>&1
        elif command -v dnf5 &>/dev/null; then
            dnf5 remove -y $pkgs 2>&1
        elif command -v dnf &>/dev/null; then
            dnf remove -y $pkgs 2>&1
        else
            yum remove -y $pkgs 2>&1
        fi
    else
        echo "No ${PKG_PREFIX} packages found to remove."
    fi
    echo "Removal complete."
}

remove_packages_apk() {
    section_header "Removing .apk packages"
    local pkgs
    pkgs="$(apk info 2>/dev/null | grep -E "^${PKG_PREFIX}(-|$)" || true)"
    if [[ -n "$pkgs" ]]; then
        echo "Removing: ${pkgs//$'\n'/ }"
        # shellcheck disable=SC2086
        apk del $pkgs 2>&1
    else
        echo "No ${PKG_PREFIX} packages found to remove."
    fi
    echo "Removal complete."
}

###############################################################################
# Tests
###############################################################################
test_binaries() {
    section_header "Test: Binaries"
    for bin in "${VALKEY_BINS[@]}"; do
        assert_executable "/usr/bin/$bin" "$bin"
    done
    assert_command_succeeds "valkey-server --version" valkey-server --version
    assert_command_succeeds "valkey-cli --version" valkey-cli --version

    # Version checks
    if [[ -n "$EXPECTED_VERSION" ]]; then
        # valkey-server --version uses VALKEY_VERSION (correct).
        # valkey-cli --version uses REDIS_VERSION in 7.2.x (upstream bug:
        # reports Redis compat version 7.2.4 instead of actual Valkey version).
        # Only check valkey-server for the expected version; for valkey-cli
        # just verify it runs and reports *some* version.
        local ver_output
        ver_output="$(valkey-server --version 2>&1)" || true
        if [[ "$ver_output" == *"$EXPECTED_VERSION"* ]]; then
            pass "valkey-server version contains $EXPECTED_VERSION"
        else
            fail "valkey-server version contains $EXPECTED_VERSION (got: $ver_output)"
        fi

        # Skip valkey-cli version check for 7.x — upstream bug: valkey-cli.c
        # uses REDIS_VERSION ("7.2.4") instead of VALKEY_VERSION
        if [[ "$EXPECTED_VERSION" == 7.* ]]; then
            skip "valkey-cli version check (7.x uses REDIS_VERSION compat)"
        else
            ver_output="$(valkey-cli --version 2>&1)" || true
            if [[ "$ver_output" == *"$EXPECTED_VERSION"* ]]; then
                pass "valkey-cli version contains $EXPECTED_VERSION"
            else
                fail "valkey-cli version contains $EXPECTED_VERSION (got: $ver_output)"
            fi
        fi
    fi
}

test_user_group() {
    section_header "Test: User & Group"
    if id valkey &>/dev/null; then
        pass "valkey user exists"
    else
        fail "valkey user exists"
    fi

    if getent group valkey &>/dev/null; then
        pass "valkey group exists"
    else
        fail "valkey group exists"
    fi

    local home_dir
    home_dir="$(getent passwd valkey | cut -d: -f6)" || true
    if [[ "$home_dir" == "/var/lib/valkey" ]]; then
        pass "valkey home dir is /var/lib/valkey"
    else
        fail "valkey home dir is /var/lib/valkey (got: $home_dir)"
    fi
}

# True when the packages under test are Valkey 9.2 or later.
is_9_2_or_later() {
    [[ "$(printf '%s\n' 9.2 "$EXPECTED_VERSION" | sort -V | head -1)" == "9.2" ]]
}

test_directories() {
    section_header "Test: Directories & Permissions"

    assert_dir_exists /var/lib/valkey
    assert_owner /var/lib/valkey "valkey:valkey"
    assert_perms /var/lib/valkey 750

    assert_dir_exists /var/log/valkey
    if [[ "$OS_FAMILY" == "deb" ]]; then
        assert_owner /var/log/valkey "valkey:adm"
        assert_perms /var/log/valkey 2750
    else
        assert_owner /var/log/valkey "valkey:valkey"
        assert_perms /var/log/valkey 750
    fi

    assert_dir_exists /etc/valkey
    if [[ "$OS_FAMILY" == "deb" ]]; then
        assert_owner /etc/valkey "valkey:valkey"
        assert_perms /etc/valkey 2770
    elif [[ "$OS_FAMILY" == "apk" ]]; then
        # Group-writable so Sentinel can save its config (see APKBUILD).
        assert_owner /etc/valkey "root:valkey"
        assert_perms /etc/valkey 2770
    elif is_9_2_or_later; then
        # Sentinel must be able to create temp files in its config dir; the
        # sticky bit keeps root-owned configs there from being replaced.
        assert_owner /etc/valkey "root:valkey"
        assert_perms /etc/valkey 1770
    else
        assert_owner /etc/valkey "root:root"
        assert_perms /etc/valkey 755
    fi
}

test_config_files() {
    section_header "Test: Config Files"

    if [[ "$OS_FAMILY" == "deb" ]]; then
        assert_file_exists /etc/valkey/valkey.conf "valkey.conf"
        assert_owner /etc/valkey/valkey.conf "valkey:valkey" "valkey.conf"
        assert_perms /etc/valkey/valkey.conf 640 "valkey.conf"

        assert_file_exists /etc/valkey/sentinel.conf "sentinel.conf"
        assert_owner /etc/valkey/sentinel.conf "valkey:valkey" "sentinel.conf"
        assert_perms /etc/valkey/sentinel.conf 640 "sentinel.conf"
    else
        assert_file_exists /etc/valkey/default.conf "default.conf"
        assert_owner /etc/valkey/default.conf "root:valkey" "default.conf"
        assert_perms /etc/valkey/default.conf 640 "default.conf"

        assert_file_exists /etc/valkey/sentinel-default.conf "sentinel-default.conf"
        # Sentinel configs from older packages include this file.
        assert_file_exists /etc/valkey/includes/sentinel.defaults.conf "includes/sentinel.defaults.conf"
        if is_9_2_or_later; then
            # Sentinel replaces this file when it saves state, so it owns it.
            assert_owner /etc/valkey/sentinel-default.conf "valkey:valkey" "sentinel-default.conf"
            assert_perms /etc/valkey/sentinel-default.conf 640 "sentinel-default.conf"
        else
            assert_owner /etc/valkey/sentinel-default.conf "root:valkey" "sentinel-default.conf"
            assert_perms /etc/valkey/sentinel-default.conf 660 "sentinel-default.conf"
        fi
    fi
}

test_systemd_unit_files() {
    section_header "Test: Systemd Unit Files"

    require_systemd "unit file tests" || return 0

    if [[ "$OS_FAMILY" == "deb" ]]; then
        assert_file_exists /lib/systemd/system/valkey-server.service "valkey-server.service"
        assert_file_exists /lib/systemd/system/valkey-server@.service "valkey-server@.service (templated)"
        assert_file_exists /lib/systemd/system/valkey-sentinel.service "valkey-sentinel.service"
        assert_file_exists /lib/systemd/system/valkey-sentinel@.service "valkey-sentinel@.service (templated)"
    else
        assert_file_exists /usr/lib/systemd/system/valkey@.service "valkey@.service"
        assert_file_exists /usr/lib/systemd/system/valkey-sentinel@.service "valkey-sentinel@.service"
        assert_file_exists /usr/lib/systemd/system/valkey.target "valkey.target"
        assert_file_exists /usr/lib/systemd/system/valkey-sentinel.target "valkey-sentinel.target"
        assert_file_exists /usr/lib/tmpfiles.d/valkey.conf "tmpfiles.d/valkey.conf"
        if [[ -f /usr/lib/sysctl.d/00-valkey.conf ]]; then
            pass "sysctl.d/00-valkey.conf exists"
        elif [[ -f /etc/sysctl.d/00-valkey.conf ]]; then
            pass "sysctl.d/00-valkey.conf exists (in /etc)"
        else
            fail "sysctl.d/00-valkey.conf exists (not found in /usr/lib or /etc)"
        fi
    fi
}

test_systemd_service_hardening() {
    section_header "Test: Systemd Service Hardening"

    require_systemd "service hardening tests" || return 0

    local server_service
    server_service="$(server_service_name)"

    # Detect systemd version for feature-gating
    local sd_ver
    sd_ver=$(systemctl --version 2>/dev/null | head -1 | awk '{print $2}')
    sd_ver=${sd_ver:-0}

    # Common properties (both deb and rpm)
    local common_props=(
        "Type:notify"
        "User:valkey"
        "Group:valkey"
        "PrivateTmp:yes"
        "ProtectHome:yes"
        "PrivateDevices:yes"
        "ProtectKernelTunables:yes"
        "ProtectKernelModules:yes"
        "ProtectControlGroups:yes"
        "NoNewPrivileges:yes"
        "RestrictNamespaces:yes"
        "RestrictSUIDSGID:yes"
        "RestrictRealtime:yes"
    )

    # ProtectHostname requires systemd >= 242
    if [[ "$sd_ver" -ge 242 ]]; then
        common_props+=("ProtectHostname:yes")
    else
        skip "ProtectHostname (systemd $sd_ver < 242)"
    fi

    # ProtectKernelLogs requires systemd >= 244
    if [[ "$sd_ver" -ge 244 ]]; then
        common_props+=("ProtectKernelLogs:yes")
    else
        skip "ProtectKernelLogs (systemd $sd_ver < 244)"
    fi

    # ProtectClock requires systemd >= 247
    if [[ "$sd_ver" -ge 247 ]]; then
        common_props+=("ProtectClock:yes")
    else
        skip "ProtectClock (systemd $sd_ver < 247)"
    fi

    for entry in "${common_props[@]}"; do
        local prop="${entry%%:*}" expected="${entry#*:}"
        assert_systemd_property "$server_service" "$prop" "$expected"
    done

    # Deb-specific properties
    if [[ "$OS_FAMILY" == "deb" ]]; then
        assert_systemd_property "$server_service" "ProtectSystem" "strict"
        assert_systemd_property "$server_service" "LimitNOFILE" "65535"
        assert_systemd_property "$server_service" "LimitNOFILESoft" "65535"
        assert_systemd_property "$server_service" "MemoryDenyWriteExecute" "yes"
        assert_systemd_property "$server_service" "PrivateUsers" "yes"
        assert_systemd_property "$server_service" "LockPersonality" "yes"
        assert_systemd_property "$server_service" "Restart" "always"
    fi

    # RPM-specific properties
    if [[ "$OS_FAMILY" == "rpm" ]]; then
        assert_systemd_property "$server_service" "ProtectSystem" "full"
        assert_systemd_property "$server_service" "LimitNOFILE" "10240"
        assert_systemd_property "$server_service" "LimitNOFILESoft" "10240"
        assert_systemd_property "$server_service" "Restart" "on-failure"
    fi
}

test_systemd_enable_disable() {
    section_header "Test: Systemd Enable/Disable"

    require_systemd "enable/disable tests" || return 0

    local server_service sentinel_service
    server_service="$(server_service_name)"
    sentinel_service="$(sentinel_service_name)"

    for svc in "$server_service" "$sentinel_service"; do
        # Enable
        if systemctl enable "$svc" >/dev/null 2>&1; then
            pass "systemctl enable $svc"
        else
            fail "systemctl enable $svc"
        fi

        local state
        state="$(systemctl is-enabled "$svc" 2>/dev/null)" || true
        if [[ "$state" == "enabled" ]]; then
            pass "$svc is enabled"
        else
            fail "$svc is enabled (got: $state)"
        fi

        # Disable
        if systemctl disable "$svc" >/dev/null 2>&1; then
            pass "systemctl disable $svc"
        else
            fail "systemctl disable $svc"
        fi

        state="$(systemctl is-enabled "$svc" 2>/dev/null)" || true
        if [[ "$state" == "disabled" ]]; then
            pass "$svc is disabled"
        else
            fail "$svc is disabled (got: $state)"
        fi
    done
}

test_systemd_start_stop_restart() {
    section_header "Test: Systemd Start/Stop/Restart"

    require_systemd "start/stop/restart tests" || return 0

    local server_service sentinel_service
    server_service="$(server_service_name)"
    sentinel_service="$(sentinel_service_name)"

    for svc in "$server_service" "$sentinel_service"; do
        # Start
        if systemctl start "$svc" 2>&1; then
            pass "start $svc"
        else
            fail "start $svc"
            journalctl -u "$svc" --no-pager -n 20 2>&1 || true
            continue
        fi

        if wait_for_service "$svc" 15; then
            pass "$svc is active after start"
        else
            fail "$svc is active after start (timed out)"
            systemctl stop "$svc" 2>/dev/null || true
            continue
        fi

        # Get PID before restart
        local pid_before
        pid_before="$(systemctl show "$svc" --property=MainPID --value 2>/dev/null)" || true

        # Restart
        if systemctl restart "$svc" 2>&1; then
            pass "restart $svc"
        else
            fail "restart $svc"
            journalctl -u "$svc" --no-pager -n 20 2>&1 || true
            systemctl stop "$svc" 2>/dev/null || true
            continue
        fi

        if wait_for_service "$svc" 15; then
            pass "$svc is active after restart"
        else
            fail "$svc is active after restart (timed out)"
            systemctl stop "$svc" 2>/dev/null || true
            continue
        fi

        # Verify PID changed
        local pid_after
        pid_after="$(systemctl show "$svc" --property=MainPID --value 2>/dev/null)" || true
        if [[ -n "$pid_after" ]] && [[ "$pid_after" != "0" ]] && [[ "$pid_after" != "$pid_before" ]]; then
            pass "$svc PID changed after restart ($pid_before -> $pid_after)"
        else
            fail "$svc PID changed after restart (before=$pid_before after=$pid_after)"
        fi

        # Stop
        if systemctl stop "$svc" 2>&1; then
            pass "stop $svc"
        else
            fail "stop $svc"
        fi
        sleep 1

        if ! systemctl is-active --quiet "$svc" 2>/dev/null; then
            pass "$svc is inactive after stop"
        else
            fail "$svc is inactive after stop (still active)"
        fi

        # Stop again — should be idempotent
        if systemctl stop "$svc" 2>&1; then
            pass "stop $svc (idempotent)"
        else
            fail "stop $svc (idempotent)"
        fi
    done
}

test_systemd_runtime_environment() {
    section_header "Test: Systemd Runtime Environment"

    require_systemd "runtime environment tests" || return 0

    local server_service pid_file
    server_service="$(server_service_name)"
    if [[ "$OS_FAMILY" == "deb" ]]; then
        pid_file="/run/valkey/valkey-server.pid"
    else
        pid_file="/run/valkey/default.pid"
    fi

    echo "Starting $server_service..."
    if ! systemctl start "$server_service" 2>&1; then
        fail "start $server_service for runtime checks"
        journalctl -u "$server_service" --no-pager -n 20 2>&1 || true
        return
    fi

    if ! wait_for_service "$server_service" 15; then
        fail "$server_service active for runtime checks (timed out)"
        journalctl -u "$server_service" --no-pager -n 20 2>&1 || true
        systemctl stop "$server_service" 2>/dev/null || true
        return
    fi

    # Runtime directory
    assert_dir_exists /run/valkey "/run/valkey"

    # PID file
    if [[ -f "$pid_file" ]]; then
        pass "PID file exists: $pid_file"
    else
        fail "PID file exists: $pid_file"
    fi

    # Journal entries
    local journal_output
    journal_output="$(journalctl -u "$server_service" --no-pager -n 5 2>&1)" || true
    if [[ -n "$journal_output" ]]; then
        pass "journal has entries for $server_service"
    else
        fail "journal has entries for $server_service (empty output)"
    fi

    # Listening port
    if command -v ss &>/dev/null; then
        local ss_output
        ss_output="$(ss -tlnp 2>/dev/null)" || true
        if [[ "$ss_output" == *":6379 "* ]] || [[ "$ss_output" == *":6379"* ]]; then
            pass "listening on port 6379"
        else
            fail "listening on port 6379 (not found in ss output)"
        fi
    else
        skip "ss not available — skipping port check"
    fi

    echo "Stopping $server_service..."
    systemctl stop "$server_service" 2>/dev/null || true
    sleep 1
}

test_systemd_restart_on_failure() {
    section_header "Test: Systemd Restart on Failure"

    require_systemd "restart-on-failure tests" || return 0

    local server_service
    server_service="$(server_service_name)"

    echo "Starting $server_service..."
    if ! systemctl start "$server_service" 2>&1; then
        fail "start $server_service for restart test"
        journalctl -u "$server_service" --no-pager -n 20 2>&1 || true
        return
    fi

    if ! wait_for_service "$server_service" 15; then
        fail "$server_service active for restart test (timed out)"
        systemctl stop "$server_service" 2>/dev/null || true
        return
    fi

    # Get original PID
    local old_pid
    old_pid="$(systemctl show "$server_service" --property=MainPID --value 2>/dev/null)" || true
    if [[ -z "$old_pid" ]] || [[ "$old_pid" == "0" ]]; then
        fail "get MainPID for restart test (got: $old_pid)"
        systemctl stop "$server_service" 2>/dev/null || true
        return
    fi
    echo "Original PID: $old_pid"

    # Kill with SEGV to trigger on-failure restart
    echo "Sending SIGSEGV to PID $old_pid..."
    kill -SEGV "$old_pid" 2>/dev/null || true

    # Wait for systemd to start a new process. The crash handler writes its
    # bug report (stack trace, memory test) before the old process exits,
    # which can take seconds on slow runners; until then the unit is still
    # active with the old MainPID, so is-active alone proves nothing.
    local new_pid="" elapsed=0
    while [[ $elapsed -lt 60 ]]; do
        new_pid="$(systemctl show "$server_service" --property=MainPID --value 2>/dev/null)" || true
        if [[ -n "$new_pid" ]] && [[ "$new_pid" != "0" ]] && [[ "$new_pid" != "$old_pid" ]] \
            && systemctl is-active --quiet "$server_service" 2>/dev/null; then
            break
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    if [[ $elapsed -lt 60 ]]; then
        pass "$server_service restarted after SIGSEGV"
        pass "new PID ($new_pid) differs from old PID ($old_pid)"
    else
        fail "$server_service restarted after SIGSEGV (MainPID still ${new_pid:-unset} after 60s)"
    fi

    echo "Stopping $server_service..."
    systemctl stop "$server_service" 2>/dev/null || true
    sleep 1
}

test_systemd_targets() {
    section_header "Test: Systemd Targets (RPM)"

    if [[ "$OS_FAMILY" != "rpm" ]]; then
        skip "not RPM — skipping target tests"
        return
    fi

    require_systemd "target tests" || return 0

    local target_output
    target_output="$(systemctl list-unit-files valkey.target 2>/dev/null)" || true
    if [[ "$target_output" == *"valkey.target"* ]]; then
        pass "valkey.target is loaded"
    else
        fail "valkey.target is loaded (not found in unit files)"
    fi

    target_output="$(systemctl list-unit-files valkey-sentinel.target 2>/dev/null)" || true
    if [[ "$target_output" == *"valkey-sentinel.target"* ]]; then
        pass "valkey-sentinel.target is loaded"
    else
        fail "valkey-sentinel.target is loaded (not found in unit files)"
    fi
}

test_systemd_tmpfiles_sysctl() {
    section_header "Test: Systemd Tmpfiles & Sysctl (RPM)"

    if [[ "$OS_FAMILY" != "rpm" ]]; then
        skip "not RPM — skipping tmpfiles/sysctl tests"
        return
    fi

    # Tmpfiles config
    assert_file_exists /usr/lib/tmpfiles.d/valkey.conf "tmpfiles.d/valkey.conf"

    # Sysctl config
    if [[ -f /usr/lib/sysctl.d/00-valkey.conf ]]; then
        pass "sysctl.d/00-valkey.conf exists"
    elif [[ -f /etc/sysctl.d/00-valkey.conf ]]; then
        pass "sysctl.d/00-valkey.conf exists (in /etc)"
    else
        fail "sysctl.d/00-valkey.conf exists (not found)"
    fi

    # Check sysctl values — these cannot be set inside containers (shared with host)
    local somaxconn
    somaxconn="$(sysctl -n net.core.somaxconn 2>/dev/null)" || true
    if [[ -n "$somaxconn" ]] && [[ "$somaxconn" -ge 512 ]]; then
        pass "net.core.somaxconn >= 512 (value: $somaxconn)"
    elif [[ -n "$somaxconn" ]]; then
        skip "net.core.somaxconn not applied (got: $somaxconn, likely container)"
    else
        skip "cannot read net.core.somaxconn"
    fi

    local overcommit
    overcommit="$(sysctl -n vm.overcommit_memory 2>/dev/null)" || true
    if [[ "$overcommit" == "1" ]]; then
        pass "vm.overcommit_memory = 1"
    elif [[ -n "$overcommit" ]]; then
        skip "vm.overcommit_memory not applied (got: $overcommit, likely container)"
    else
        skip "cannot read vm.overcommit_memory"
    fi
}

test_valkey_server_service() {
    section_header "Test: Valkey Server Service"

    if ! has_systemd; then
        skip "systemd not available (not PID 1) — skipping service tests"
        return
    fi

    local service_name
    service_name="$(server_service_name)"

    echo "Starting $service_name..."
    if ! systemctl start "$service_name" 2>&1; then
        fail "start $service_name"
        echo "--- journalctl output ---"
        journalctl -u "$service_name" --no-pager -n 30 2>&1 || true
        echo "---"
        return
    fi

    if wait_for_service "$service_name" 15; then
        pass "service $service_name is active"
    else
        fail "service $service_name is active (timed out after 15s)"
        journalctl -u "$service_name" --no-pager -n 20 2>&1 || true
        return
    fi

    # PING/PONG test
    local ping_result
    ping_result="$(valkey-cli PING 2>&1)" || true
    if [[ "$ping_result" == "PONG" ]]; then
        pass "valkey-cli PING → PONG"
    else
        fail "valkey-cli PING → PONG (got: $ping_result)"
    fi

    # SET/GET functional test
    valkey-cli SET __test_key__ "hello_valkey" >/dev/null 2>&1 || true
    local get_result
    get_result="$(valkey-cli GET __test_key__ 2>&1)" || true
    if [[ "$get_result" == "hello_valkey" ]]; then
        pass "valkey-cli SET/GET functional"
    else
        fail "valkey-cli SET/GET functional (got: $get_result)"
    fi
    valkey-cli DEL __test_key__ >/dev/null 2>&1 || true

    # Process runs as valkey user
    local proc_user=""
    # Try ps -C first, then pgrep + ps fallback (ps -C may not match on all distros)
    proc_user="$(ps -o user= -C valkey-server 2>/dev/null | head -1 | tr -d ' ')" || true
    if [[ -z "$proc_user" ]]; then
        local pid
        pid="$(pgrep -x valkey-server 2>/dev/null | head -1)" || true
        if [[ -z "$pid" ]]; then
            pid="$(pgrep -f 'valkey-server' 2>/dev/null | head -1)" || true
        fi
        if [[ -n "$pid" ]]; then
            proc_user="$(ps -o user= -p "$pid" 2>/dev/null | tr -d ' ')" || true
        fi
    fi
    if [[ "$proc_user" == "valkey" ]]; then
        pass "valkey-server runs as valkey user"
    else
        fail "valkey-server runs as valkey user (got: '$proc_user')"
    fi

    # Stop service
    echo "Stopping $service_name..."
    systemctl stop "$service_name" 2>&1 || true
    sleep 1

    if ! systemctl is-active --quiet "$service_name" 2>/dev/null; then
        pass "service $service_name stopped"
    else
        fail "service $service_name stopped (still active)"
    fi
}

test_valkey_sentinel_service() {
    section_header "Test: Valkey Sentinel Service"

    if ! has_systemd; then
        skip "systemd not available (not PID 1) — skipping sentinel service tests"
        return
    fi

    local service_name
    service_name="$(sentinel_service_name)"

    echo "Starting $service_name..."
    if ! systemctl start "$service_name" 2>&1; then
        fail "start $service_name"
        journalctl -u "$service_name" --no-pager -n 30 2>&1 || true
        return
    fi

    if wait_for_service "$service_name" 15; then
        pass "service $service_name is active"
    else
        fail "service $service_name is active (timed out after 15s)"
        journalctl -u "$service_name" --no-pager -n 20 2>&1 || true
        return
    fi

    # PING sentinel on port 26379
    local ping_result
    ping_result="$(valkey-cli -p 26379 PING 2>&1)" || true
    if [[ "$ping_result" == "PONG" ]]; then
        pass "valkey-cli -p 26379 PING → PONG"
    else
        fail "valkey-cli -p 26379 PING → PONG (got: $ping_result)"
    fi

    # Sentinel saves its ID to its config on first start. If it cannot save,
    # it picks a new ID on every restart and loses its failover state too.
    if is_9_2_or_later; then
        local sentinel_id new_id="" i
        sentinel_id="$(valkey-cli --raw -p 26379 SENTINEL MYID 2>/dev/null)" || true
        if [[ "$sentinel_id" =~ ^[0-9a-f]{40}$ ]] &&
            systemctl restart "$service_name" 2>&1 &&
            wait_for_service "$service_name" 15; then
            for i in 1 2 3 4 5 6 7 8 9 10; do
                new_id="$(valkey-cli --raw -p 26379 SENTINEL MYID 2>/dev/null)" || true
                [[ -n "$new_id" ]] && break
                sleep 0.5
            done
        fi
        if [[ "$sentinel_id" =~ ^[0-9a-f]{40}$ && "$new_id" == "$sentinel_id" ]]; then
            pass "Sentinel ID survives a service restart"
        else
            fail "Sentinel ID survives a service restart (before: ${sentinel_id:-none}, after: ${new_id:-none})"
            journalctl -u "$service_name" --no-pager -n 20 2>&1 || true
        fi
    fi

    # Stop sentinel
    echo "Stopping $service_name..."
    systemctl stop "$service_name" 2>&1 || true
    sleep 1

    if ! systemctl is-active --quiet "$service_name" 2>/dev/null; then
        pass "service $service_name stopped"
    else
        fail "service $service_name stopped (still active)"
    fi
}

test_openrc_scripts() {
    section_header "Test: OpenRC Scripts"
    if [[ "$OS_FAMILY" != "apk" ]]; then
        skip "OpenRC script tests (Alpine only)"
        return
    fi
    assert_executable /etc/init.d/valkey "init.d/valkey"
    assert_executable /etc/init.d/valkey-sentinel "init.d/valkey-sentinel"
    assert_file_exists /etc/conf.d/valkey "conf.d/valkey"
    assert_file_exists /etc/conf.d/valkey-sentinel "conf.d/valkey-sentinel"
}

test_openrc_enable_disable() {
    section_header "Test: OpenRC Enable/Disable"
    [[ "$OS_FAMILY" == "apk" ]] || return 0
    require_openrc "enable/disable tests" || return 0

    local svc
    for svc in valkey valkey-sentinel; do
        if rc-update add "$svc" default >/dev/null 2>&1 \
            && rc-update show default 2>/dev/null | grep -qw "$svc"; then
            pass "rc-update add $svc default"
        else
            fail "rc-update add $svc default"
        fi
        if rc-update del "$svc" default >/dev/null 2>&1 \
            && ! rc-update show default 2>/dev/null | grep -qw "$svc"; then
            pass "rc-update del $svc default"
        else
            fail "rc-update del $svc default"
        fi
    done
}

test_openrc_server() {
    section_header "Test: Valkey Server Service (OpenRC)"
    [[ "$OS_FAMILY" == "apk" ]] || return 0
    require_openrc "server service tests" || return 0

    if ! rc-service valkey start 2>&1; then
        fail "rc-service valkey start"
        tail -n 20 /var/log/valkey/default.log 2>/dev/null || true
        return
    fi
    if wait_for_server_pid /run/valkey/default.pid 15; then
        pass "valkey started (pidfile /run/valkey/default.pid)"
    else
        fail "valkey started (no live pid in /run/valkey/default.pid)"
        tail -n 20 /var/log/valkey/default.log 2>/dev/null || true
        return
    fi

    local result pid1 pid2 pid3
    result="$(valkey-cli PING 2>&1)" || true
    if [[ "$result" == "PONG" ]]; then
        pass "valkey-cli PING → PONG"
    else
        fail "valkey-cli PING → PONG (got: $result)"
    fi

    valkey-cli SET __test_key__ "hello_valkey" >/dev/null 2>&1 || true
    result="$(valkey-cli GET __test_key__ 2>&1)" || true
    if [[ "$result" == "hello_valkey" ]]; then
        pass "valkey-cli SET/GET functional"
    else
        fail "valkey-cli SET/GET functional (got: $result)"
    fi

    pid1="$(server_pid)"
    result="$(stat -c %U "/proc/$pid1" 2>/dev/null)" || true
    if [[ "$result" == "valkey" ]]; then
        pass "valkey-server runs as valkey user"
    else
        fail "valkey-server runs as valkey user (got: '$result')"
    fi

    result="$(valkey-cli CONFIG GET dir 2>/dev/null | tail -n 1)" || true
    if [[ "$result" == "/var/lib/valkey/default" ]]; then
        pass "data dir is /var/lib/valkey/default"
    else
        fail "data dir is /var/lib/valkey/default (got: $result)"
    fi
    if valkey-cli SAVE >/dev/null 2>&1 && [[ -f /var/lib/valkey/default/dump.rdb ]]; then
        pass "SAVE writes /var/lib/valkey/default/dump.rdb"
    else
        fail "SAVE writes /var/lib/valkey/default/dump.rdb"
    fi
    assert_file_exists /var/log/valkey/default.log "server log"

    if rc-service valkey restart >/dev/null 2>&1 && sleep 1 && wait_for_server_pid /run/valkey/default.pid 15; then
        pid2="$(server_pid)"
        if [[ "$pid2" != "$pid1" ]]; then
            pass "rc-service valkey restart (new PID $pid2)"
        else
            fail "rc-service valkey restart (PID unchanged: $pid2)"
        fi
    else
        fail "rc-service valkey restart"
    fi

    # supervise-daemon brings the server back after a crash.
    pid2="$(server_pid)"
    kill -9 "$pid2" 2>/dev/null || true
    sleep 4
    pid3="$(server_pid)"
    if [[ -n "$pid3" && "$pid3" != "$pid2" ]] && [[ "$(valkey-cli PING 2>&1)" == "PONG" ]]; then
        pass "supervise-daemon respawned valkey-server after kill -9"
    else
        fail "supervise-daemon respawned valkey-server after kill -9"
    fi

    rc-service valkey stop >/dev/null 2>&1 || true
    sleep 1
    if ! rc-service valkey status >/dev/null 2>&1 && ! pgrep -f '^/usr/bin/valkey-server' >/dev/null 2>&1; then
        pass "rc-service valkey stop"
    else
        fail "rc-service valkey stop (still running)"
    fi
}

test_openrc_sentinel() {
    section_header "Test: Valkey Sentinel Service (OpenRC)"
    [[ "$OS_FAMILY" == "apk" ]] || return 0
    require_openrc "sentinel service tests" || return 0

    if ! rc-service valkey-sentinel start 2>&1 \
        || ! wait_for_server_pid /run/valkey/sentinel-default.pid 15; then
        fail "rc-service valkey-sentinel start"
        tail -n 20 /var/log/valkey/sentinel-default.log 2>/dev/null || true
        return
    fi
    pass "rc-service valkey-sentinel start"

    local result
    result="$(valkey-cli -p 26379 PING 2>&1)" || true
    if [[ "$result" == "PONG" ]]; then
        pass "valkey-cli -p 26379 PING → PONG"
    else
        fail "valkey-cli -p 26379 PING → PONG (got: $result)"
    fi

    # Sentinel saves by writing a temp file in /etc/valkey and renaming it.
    if valkey-cli -p 26379 SENTINEL CONFIG SET resolve-hostnames yes >/dev/null 2>&1 \
        && grep -q 'resolve-hostnames yes' /etc/valkey/sentinel-default.conf; then
        pass "sentinel saves its config file"
    else
        fail "sentinel saves its config file"
        tail -n 5 /var/log/valkey/sentinel-default.log 2>/dev/null || true
    fi

    rc-service valkey-sentinel stop >/dev/null 2>&1 || true
    sleep 1
    if ! pgrep -f '^/usr/bin/valkey-sentinel' >/dev/null 2>&1 \
        && ! pgrep -f '^/usr/bin/valkey-server.*26379' >/dev/null 2>&1; then
        pass "rc-service valkey-sentinel stop"
    else
        fail "rc-service valkey-sentinel stop (still running)"
    fi
}

test_openrc_instances() {
    section_header "Test: OpenRC Instances"
    [[ "$OS_FAMILY" == "apk" ]] || return 0
    require_openrc "instance tests" || return 0

    # Extra instance: /etc/init.d/valkey.<name> -> /etc/valkey/<name>.conf
    ln -sf valkey /etc/init.d/valkey.pkgtest
    printf '%s\n' 'include /etc/valkey/includes/valkey.defaults.conf' 'port 6390' \
        'dir /var/lib/valkey/pkgtest/' 'pidfile /run/valkey/pkgtest.pid' \
        'logfile /var/log/valkey/pkgtest.log' > /etc/valkey/pkgtest.conf
    if rc-service valkey.pkgtest start >/dev/null 2>&1 \
        && [[ "$(valkey-cli -p 6390 PING 2>&1)" == "PONG" ]]; then
        pass "instance valkey.pkgtest serves on port 6390"
    else
        fail "instance valkey.pkgtest serves on port 6390"
    fi
    assert_owner /var/lib/valkey/pkgtest "valkey:valkey" "instance data dir"

    # A start that fails right away (port 6390 is taken) must be reported.
    ln -sf valkey /etc/init.d/valkey.pkgtest-clash
    sed -e 's/pkgtest/pkgtest-clash/g' /etc/valkey/pkgtest.conf > /etc/valkey/pkgtest-clash.conf
    if ! rc-service valkey.pkgtest-clash start >/dev/null 2>&1 \
        && ! rc-service valkey.pkgtest-clash status >/dev/null 2>&1; then
        pass "failed start (port in use) is reported and left stopped"
    else
        fail "failed start (port in use) is reported and left stopped"
        rc-service valkey.pkgtest-clash stop >/dev/null 2>&1 || true
    fi
    rc-service valkey.pkgtest stop >/dev/null 2>&1 || true

    # Paths in an instance config (which the valkey group can rewrite) must
    # not be acted on as root.
    echo keep > /etc/valkey-pkgtest-marker
    ln -sf valkey /etc/init.d/valkey.pkgtest-evil
    printf '%s\n' 'include /etc/valkey/includes/valkey.defaults.conf' 'PORT 6391' \
        'DIR /etc/valkey-pkgtest-pwned' 'PIDFILE /etc/valkey-pkgtest-marker' \
        'logfile /var/log/valkey/pkgtest-evil.log' > /etc/valkey/pkgtest-evil.conf
    rc-service valkey.pkgtest-evil start >/dev/null 2>&1 || true
    rc-service valkey.pkgtest-evil stop >/dev/null 2>&1 || true
    if [[ ! -e /etc/valkey-pkgtest-pwned && "$(cat /etc/valkey-pkgtest-marker 2>/dev/null)" == "keep" ]]; then
        pass "config dir/pidfile paths are not created or deleted as root"
    else
        fail "config dir/pidfile paths are not created or deleted as root"
    fi

    rm -f /etc/init.d/valkey.pkgtest /etc/init.d/valkey.pkgtest-clash /etc/init.d/valkey.pkgtest-evil \
        /etc/valkey/pkgtest*.conf /etc/valkey-pkgtest-marker
    rm -rf /etc/valkey-pkgtest-pwned
}

test_compat_redis() {
    section_header "Test: Redis Compatibility"

    for bin in "${REDIS_BINS[@]}"; do
        assert_symlink "/usr/bin/$bin" "$bin"
    done

    assert_command_succeeds "redis-cli --version" redis-cli --version

    if [[ "$OS_FAMILY" == "rpm" ]]; then
        # _libexecdir varies: /usr/libexec on most distros, /usr/lib on SUSE
        if [[ -f /usr/libexec/migrate_redis_to_valkey.bash ]]; then
            pass "migrate_redis_to_valkey.bash exists"
        elif [[ -f /usr/lib/migrate_redis_to_valkey.bash ]]; then
            pass "migrate_redis_to_valkey.bash exists (in /usr/lib)"
        else
            fail "migrate_redis_to_valkey.bash exists (not found in /usr/libexec or /usr/lib)"
        fi
    fi
}

test_dev_headers() {
    section_header "Test: Dev Headers"

    assert_file_exists /usr/include/valkeymodule.h "valkeymodule.h"
    assert_file_exists /usr/include/redismodule.h "redismodule.h"

    if [[ "$OS_FAMILY" == "rpm" ]]; then
        assert_file_exists /usr/lib/rpm/macros.d/macros.valkey "macros.valkey"
    fi
}

test_logrotate() {
    section_header "Test: Logrotate"

    local found=0
    for f in /etc/logrotate.d/*valkey*; do
        if [[ -f "$f" ]]; then
            found=1
            pass "logrotate config exists: $f"
        fi
    done
    if [[ $found -eq 0 ]]; then
        fail "logrotate config exists in /etc/logrotate.d/"
    fi
}

test_clean_removal() {
    section_header "Test: Clean Removal"

    # Binaries should be gone
    for bin in "${VALKEY_BINS[@]}"; do
        assert_file_not_exists "/usr/bin/$bin" "$bin"
    done

    # Redis compat symlinks should be gone
    for bin in "${REDIS_BINS[@]}"; do
        assert_file_not_exists "/usr/bin/$bin" "$bin"
    done

    # Headers should be gone
    assert_file_not_exists /usr/include/valkeymodule.h "valkeymodule.h"
    assert_file_not_exists /usr/include/redismodule.h "redismodule.h"

    # Service definitions should be gone
    if [[ "$OS_FAMILY" == "apk" ]]; then
        assert_file_not_exists /etc/init.d/valkey "init.d/valkey"
        assert_file_not_exists /etc/init.d/valkey-sentinel "init.d/valkey-sentinel"
    elif [[ "$OS_FAMILY" == "deb" ]]; then
        assert_file_not_exists /lib/systemd/system/valkey-server.service "valkey-server.service"
        assert_file_not_exists /lib/systemd/system/valkey-sentinel.service "valkey-sentinel.service"
    else
        assert_file_not_exists /usr/lib/systemd/system/valkey@.service "valkey@.service"
        assert_file_not_exists /usr/lib/systemd/system/valkey-sentinel@.service "valkey-sentinel@.service"
    fi

    # Deb purge should remove data/config/log dirs
    if [[ "$OS_FAMILY" == "deb" ]]; then
        assert_dir_not_exists /var/lib/valkey "/var/lib/valkey"
        assert_dir_not_exists /var/log/valkey "/var/log/valkey"
        assert_dir_not_exists /etc/valkey "/etc/valkey"
    fi
}

###############################################################################
# Summary
###############################################################################
print_summary() {
    local total=$((PASS_COUNT + FAIL_COUNT + SKIP_COUNT))
    local end_time
    end_time=$(date +%s)
    local duration=$((end_time - START_TIME))
    local mins=$((duration / 60))
    local secs=$((duration % 60))
    local pass_pct=0
    if [[ $total -gt 0 ]]; then
        pass_pct=$(( (PASS_COUNT * 100) / total ))
    fi

    # Build pass-rate bar (20 chars wide)
    local bar_len=20
    local filled=$(( (PASS_COUNT * bar_len) / (total > 0 ? total : 1) ))
    local empty=$((bar_len - filled))
    local bar_fill="" bar_rest=""
    for ((i=0; i<filled; i++)); do bar_fill+="#"; done
    for ((i=0; i<empty;  i++)); do bar_rest+="-"; done

    printf "\n${BOLD}================================================================${RESET}\n"
    if [[ -n "$EXPECTED_VERSION" ]]; then
        printf "${BOLD}  Test Summary — %s %s (%s)${RESET}\n" "$PKG_PREFIX" "$EXPECTED_VERSION" "$OS_FAMILY"
    else
        printf "${BOLD}  Test Summary — %s (%s)${RESET}\n" "$PKG_PREFIX" "$OS_FAMILY"
    fi
    printf "${BOLD}================================================================${RESET}\n"

    # Packages tested
    printf "\n  ${CYAN}Packages tested:${RESET}\n"
    if [[ ${#INSTALLED_PKGS[@]} -gt 0 ]]; then
        for pkg in "${INSTALLED_PKGS[@]}"; do
            printf "    %-45s\n" "$pkg"
        done
    else
        printf "    (none captured)\n"
    fi

    # Results
    printf "\n  ${CYAN}Results:${RESET}\n"
    printf "    ${GREEN}PASS : %3d${RESET}\n" "$PASS_COUNT"
    printf "    ${RED}FAIL : %3d${RESET}\n" "$FAIL_COUNT"
    printf "    ${YELLOW}SKIP : %3d${RESET}\n" "$SKIP_COUNT"
    printf "    ─────────\n"
    printf "    Total: %3d\n" "$total"

    # Pass rate bar
    printf "\n  ${CYAN}Pass rate:${RESET} [${GREEN}%s${RESET}${RED}%s${RESET}] %d%%\n" \
        "$bar_fill" "$bar_rest" "$pass_pct"

    # Duration
    printf "  ${CYAN}Duration:${RESET}  %dm %02ds\n" "$mins" "$secs"

    # Failed tests detail
    if [[ ${#FAILED_TESTS[@]} -gt 0 ]]; then
        printf "\n  ${RED}Failed tests:${RESET}\n"
        for t in "${FAILED_TESTS[@]}"; do
            printf "    ${RED}x${RESET} %s\n" "$t"
        done
    fi

    # Skipped tests detail
    if [[ ${#SKIPPED_TESTS[@]} -gt 0 ]]; then
        printf "\n  ${YELLOW}Skipped tests:${RESET}\n"
        for t in "${SKIPPED_TESTS[@]}"; do
            printf "    ${YELLOW}-${RESET} %s\n" "$t"
        done
    fi

    printf "\n${BOLD}================================================================${RESET}\n"

    if [[ $FAIL_COUNT -gt 0 ]]; then
        printf "${RED}${BOLD}  RESULT: FAILED${RESET}\n"
        printf "${BOLD}================================================================${RESET}\n"
        return 1
    else
        printf "${GREEN}${BOLD}  RESULT: PASSED${RESET}\n"
        printf "${BOLD}================================================================${RESET}\n"
        return 0
    fi
}

###############################################################################
# Main
###############################################################################
main() {
    # Parse arguments
    for arg in "$@"; do
        case "$arg" in
            --pkg-dir=*)
                PKG_DIR="${arg#*=}"
                ;;
            --version=*)
                EXPECTED_VERSION="${arg#*=}"
                ;;
            --help|-h)
                echo "Usage: $0 --pkg-dir=/path/to/packages [--version=X.Y.Z]"
                echo ""
                echo "Auto-detects OS, installs Valkey packages, runs tests,"
                echo "removes packages, and verifies clean removal."
                echo ""
                echo "Options:"
                echo "  --pkg-dir=DIR       Directory containing .deb, .rpm or .apk packages"
                echo "  --version=X.Y.Z    Expected Valkey version (auto-detected if omitted)"
                exit 0
                ;;
            *)
                echo "Unknown argument: $arg" >&2
                echo "Usage: $0 --pkg-dir=/path/to/packages [--version=X.Y.Z]" >&2
                exit 1
                ;;
        esac
    done

    START_TIME=$(date +%s)

    if [[ -z "$PKG_DIR" ]]; then
        echo "ERROR: --pkg-dir is required" >&2
        echo "Usage: $0 --pkg-dir=/path/to/packages" >&2
        exit 1
    fi

    if [[ ! -d "$PKG_DIR" ]]; then
        echo "ERROR: Package directory does not exist: $PKG_DIR" >&2
        exit 1
    fi

    # Resolve to absolute path
    PKG_DIR="$(cd "$PKG_DIR" && pwd)"

    echo "Package directory: $PKG_DIR"
    detect_os
    detect_pkg_prefix

    # Auto-detect version from package filenames if not provided
    if [[ -z "$EXPECTED_VERSION" ]]; then
        local pkg_file
        pkg_file="$(find "$PKG_DIR" -maxdepth 1 \( -name "${PKG_PREFIX}-server*" -o -name "${PKG_PREFIX}-server_*" \) \( -name '*.deb' -o -name '*.rpm' \) 2>/dev/null | head -1)"
        if [[ -n "$pkg_file" ]]; then
            EXPECTED_VERSION="$(basename "$pkg_file" | grep -oP '[\._-]\K[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
        elif [[ "$OS_FAMILY" == "apk" ]]; then
            # valkey-9.0.6-r0.apk (busybox grep has no -P)
            pkg_file="$(find "$PKG_DIR" -maxdepth 1 -name "${PKG_PREFIX}-[0-9]*.apk" 2>/dev/null | head -1)"
            if [[ -n "$pkg_file" ]]; then
                EXPECTED_VERSION="$(basename "$pkg_file" | sed -n 's/^.*-\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*$/\1/p')"
            fi
        fi
    fi

    if [[ -n "$EXPECTED_VERSION" ]]; then
        echo "Expected version: $EXPECTED_VERSION"
    fi

    # Install
    if [[ "$OS_FAMILY" == "apk" ]]; then
        install_packages_apk
    elif [[ "$OS_FAMILY" == "deb" ]]; then
        install_packages_deb
    else
        install_packages_rpm
    fi

    # Run tests — use set +e so individual failures don't abort
    set +e

    test_binaries
    test_user_group
    test_directories
    test_config_files
    test_systemd_unit_files
    test_systemd_service_hardening
    test_systemd_enable_disable
    test_systemd_start_stop_restart
    test_valkey_server_service
    test_valkey_sentinel_service
    test_systemd_runtime_environment
    test_systemd_restart_on_failure
    test_systemd_targets
    test_systemd_tmpfiles_sysctl
    test_openrc_scripts
    test_openrc_enable_disable
    test_openrc_server
    test_openrc_sentinel
    test_openrc_instances
    test_compat_redis
    test_dev_headers
    test_logrotate

    # Stop any lingering services before removal
    if has_systemd; then
        systemctl stop "$(server_service_name)" "$(sentinel_service_name)" 2>/dev/null || true
        sleep 1
    elif [[ "$OS_FAMILY" == "apk" ]] && has_openrc; then
        rc-service valkey stop >/dev/null 2>&1 || true
        rc-service valkey-sentinel stop >/dev/null 2>&1 || true
        sleep 1
    fi

    set -e

    # Remove
    if [[ "$OS_FAMILY" == "apk" ]]; then
        remove_packages_apk
    elif [[ "$OS_FAMILY" == "deb" ]]; then
        remove_packages_deb
    else
        remove_packages_rpm
    fi

    # Verify clean removal
    set +e
    test_clean_removal
    set -e

    # Summary
    print_summary
}

main "$@"
