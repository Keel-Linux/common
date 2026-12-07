#!/usr/bin/env bats
# The Garage overlay of packages/ (handbook decision 0103), on a Debian 13
# machine: what the package ships, the manifest that keel validates, the
# state of a simple installation, the user and its directories, the unit
# that does not start before keel writes /etc/garage.toml, and the daily
# repair that runs only on a healthy node.
#
# The garage package of decision 0096 is not published yet, so the CI job
# "garage" of .forgejo/workflows/packages.yml installs the overlay with
# `dpkg --force-depends` and puts a stub at /usr/bin/garage. The stub
# writes each command line it gets into /var/lib/garage/stub.log. A real
# run of Garage waits for the package.
#
# This suite writes /usr/bin/garage, /etc/garage.toml and a listener on
# [::1]:3903, starts and stops the units of the overlay, and purges the
# package at the end. It runs only where KEEL_OVERLAY_INSTALL_TEST=1 says
# the machine is disposable, as root, with keel and keel-overlay-garage
# installed. OVERLAY_DEBS names the directory of the built packages
# (keel-overlay-garage, keel-overlay-wireguard, keel-overlay-nginx).

bats_require_minimum_version 1.5.0

setup_file() {
    if [ "${KEEL_OVERLAY_INSTALL_TEST:-}" != 1 ]; then
        echo "refusing to run: this suite writes /usr/bin/garage and" \
            "/etc/garage.toml and purges keel-overlay-garage;" \
            "set KEEL_OVERLAY_INSTALL_TEST=1 on a disposable machine" >&2
        return 1
    fi
    if [ "$(id -u)" -ne 0 ]; then
        echo "refusing to run: needs root" >&2
        return 1
    fi
    if [ ! -d "${OVERLAY_DEBS:-}" ]; then
        echo "refusing to run: OVERLAY_DEBS names no directory" >&2
        return 1
    fi
}

setup() {
    TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
    PKG_DIR="$TESTS_DIR/../packages/garage"
    DEB="$(ls "$OVERLAY_DEBS"/keel-overlay-garage_*_all.deb)"
    UNIT=/usr/lib/systemd/system/garage.service
}

teardown() {
    if [ -n "${HEALTH_PID:-}" ]; then
        kill "$HEALTH_PID" 2>/dev/null || true
        wait "$HEALTH_PID" 2>/dev/null || true
    fi
}

teardown_file() {
    systemctl stop garage.service keel-garage-repair.timer \
        keel-garage-repair.service 2>/dev/null || true
}

# a stub of the garage binary: it logs its command line and, as "server",
# waits until it is stopped
install_stub() {
    cat > /usr/bin/garage <<'EOF'
#!/bin/sh
echo "$(id -un) $*" >> /var/lib/garage/stub.log
case " $* " in
    *" server "*) exec sleep infinity ;;
esac
exit 0
EOF
    chmod 0755 /usr/bin/garage
    : > /var/lib/garage/stub.log
    chown garage:garage /var/lib/garage/stub.log
}

# the admin endpoint of Garage on [::1]:3903, answering /health with the
# status of its argument
health_answers() {
    python3 - "$1" <<'EOF' &
import http.server, socket, sys
code = int(sys.argv[1])
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(code if self.path == "/health" else 404)
        self.end_headers()
    def log_message(self, *args):
        pass
class Server(http.server.HTTPServer):
    address_family = socket.AF_INET6
Server(("::1", 3903), Handler).serve_forever()
EOF
    HEALTH_PID=$!
    local tries=0
    until curl -s -o /dev/null "http://[::1]:3903/" || [ "$tries" -ge 50 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
}

# ---------------------------------------------------------------- the package

@test "the package ships the manifest, the units, the preset and nothing of Nginx" {
    run dpkg-deb -c "$DEB"
    echo "$output"
    [[ "$output" == *" ./usr/share/keel/overlays/garage.yaml"* ]]
    [[ "$output" == *" ./usr/lib/systemd/system/garage.service"* ]]
    [[ "$output" == *" ./usr/lib/systemd/system/keel-garage-repair.service"* ]]
    [[ "$output" == *" ./usr/lib/systemd/system/keel-garage-repair.timer"* ]]
    [[ "$output" == *" ./usr/lib/systemd/system-preset/20-keel-overlay-garage.preset"* ]]
    # keel renders the local endpoint, since the peers change (0103)
    [[ "$output" != *"/etc/nginx"* ]]
    # the garage package of 0096 ships the binary
    [[ "$output" != *"/usr/bin/garage"* ]]
}

@test "the package depends on garage 2.6.0 or later and on its overlays" {
    run dpkg-deb -f "$DEB" Depends
    echo "$output"
    [[ "$output" == *"garage (>= 2.6.0)"* ]]
    [[ "$output" == *"keel-overlay-wireguard"* ]]
    [[ "$output" == *"keel-overlay-nginx"* ]]
    [[ "$output" == *"keel (>= 0.12.0)"* ]]
    [[ "$output" == *"curl"* ]]
}

@test "the package version is 0.1.0" {
    run dpkg-deb -f "$DEB" Version
    [ "$output" = 0.1.0 ]
}

# --------------------------------------------------------------- the manifest

@test "the installed manifest is the one the package ships" {
    cmp "$PKG_DIR/manifest.yaml" /usr/share/keel/overlays/garage.yaml
    run dpkg-query -S /usr/share/keel/overlays/garage.yaml
    [ "$output" = "keel-overlay-garage: /usr/share/keel/overlays/garage.yaml" ]
}

@test "keel manifest validate accepts the garage overlay on this machine" {
    run keel manifest validate --kind overlay garage
    echo "keel manifest validate --kind overlay garage: $status $output"
    [ "$status" -eq 0 ]
}

@test "keel manifest validate accepts it in a tree of the three built packages" {
    local root="$BATS_TEST_TMPDIR/root"
    local name
    for name in garage wireguard nginx; do
        dpkg-deb -x "$(ls "$OVERLAY_DEBS"/keel-overlay-${name}_*_all.deb)" "$root"
    done
    run keel manifest validate --root "$root" --kind overlay garage
    echo "keel manifest validate --root: $status $output"
    [ "$status" -eq 0 ]
}

@test "the manifest opens the S3 and RPC ports on the mesh only" {
    run python3 - /usr/share/keel/overlays/garage.yaml <<'EOF'
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
assert doc["kind"] == "overlay" and doc["name"] == "garage", doc
assert doc["requires"] == ["wireguard", "nginx"], doc["requires"]
assert doc["provides"] == {"engine": "s3"}, doc.get("provides")
(process,) = doc["processes"]
assert process["unit"] == "garage.service", process
listen = {(e["port"], e["protocol"]): e for e in process["listen"]}
assert listen[(3900, "tcp")]["expose"] == "mesh"
assert listen[(3901, "tcp")]["expose"] == "mesh"
assert listen[(3903, "tcp")]["expose"] == "loopback"
assert listen[(3903, "tcp")]["address"] == "::1"
assert len(listen) == 3, listen
(data,) = doc["data"]
assert data == {"path": "/var/lib/garage", "replication": "native",
                "backup": "none"}, data
print("ok")
EOF
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "the restart check is the process alone, the quorum check only alerts" {
    # Garage's /health answers 503 when the cluster has no quorum, also on
    # a node that runs well: a restart there does not help
    run python3 - /usr/share/keel/overlays/garage.yaml <<'EOF'
import sys, yaml
checks = {c["name"]: c for c in yaml.safe_load(open(sys.argv[1]))["checks"]}
live = checks["garage-admin"]
assert live["type"] == "tcp" and live["port"] == 3903, live
assert live["address"] == "loopback" and live["on_failure"] == "restart"
quorum = checks["garage-health"]
assert quorum["type"] == "http" and quorum["port"] == 3903, quorum
assert quorum["path"] == "/health" and quorum["expect"] == 200, quorum
assert quorum["address"] == "loopback" and quorum["on_failure"] == "alert"
print("ok")
EOF
    echo "$output"
    [ "$status" -eq 0 ]
}

# -------------------------------------------------------------- the user

@test "the garage user exists, a system user with its home" {
    run getent passwd garage
    [ "$status" -eq 0 ]
    [ "$(cut -d: -f6 <<< "$output")" = /var/lib/garage ]
    [ "$(cut -d: -f7 <<< "$output")" = /usr/sbin/nologin ]
    [ "$(cut -d: -f3 <<< "$output")" -lt 1000 ]
    run getent group garage
    [ "$status" -eq 0 ]
}

@test "the data and metadata directories are 0700 and belong to garage" {
    local dir
    for dir in /var/lib/garage /var/lib/garage/data /var/lib/garage/meta; do
        [ "$(stat -c '%U:%G %a' "$dir")" = "garage:garage 700" ]
    done
}

# ----------------------------------------- the state of a simple installation

@test "garage.service and the repair timer are disabled and inactive" {
    run systemctl is-enabled garage.service
    [ "$output" = disabled ]
    run systemctl is-active garage.service
    [ "$output" = inactive ]
    run systemctl is-enabled keel-garage-repair.timer
    [ "$output" != enabled ]
    [ "$output" != masked ]
    run systemctl is-active keel-garage-repair.timer
    [ "$output" = inactive ]
}

@test "the preset says disable for the service and the timer" {
    local preset=/usr/lib/systemd/system-preset/20-keel-overlay-garage.preset
    grep -qx "disable garage.service" "$preset"
    grep -qx "disable keel-garage-repair.timer" "$preset"
}

# ------------------------------------------------------------------ the unit

@test "the unit runs the binary as garage on the configuration keel writes" {
    grep -qx "ExecStart=/usr/bin/garage -c /etc/garage.toml server" "$UNIT"
    grep -qx "User=garage" "$UNIT"
    grep -qx "Group=garage" "$UNIT"
    grep -qx "ConditionPathExists=/etc/garage.toml" "$UNIT"
    grep -qx "Restart=always" "$UNIT"
    grep -qx "RestartSec=2" "$UNIT"
    grep -qx "StartLimitIntervalSec=0" "$UNIT"
    grep -qx "LimitNOFILE=65536" "$UNIT"
    grep -qx "ProtectSystem=strict" "$UNIT"
    grep -qx "ReadWritePaths=/var/lib/garage" "$UNIT"
    grep -qx "NoNewPrivileges=true" "$UNIT"
    grep -qx "PrivateTmp=true" "$UNIT"
}

@test "the unit names no interface: keel orders it after the mesh" {
    run ! grep -q "wg-quick" "$UNIT"
}

@test "systemd accepts the units" {
    install_stub
    run systemd-analyze verify "$UNIT" \
        /usr/lib/systemd/system/keel-garage-repair.service \
        /usr/lib/systemd/system/keel-garage-repair.timer
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "with no /etc/garage.toml the service does not start" {
    install_stub
    rm -f /etc/garage.toml
    systemctl start garage.service
    run systemctl is-active garage.service
    [ "$output" = inactive ]
    run grep -c server /var/lib/garage/stub.log
    [ "$output" = 0 ]
}

@test "with /etc/garage.toml the service runs as garage and pulls in the timer" {
    install_stub
    install -m 0640 -o root -g garage /dev/null /etc/garage.toml
    systemctl start garage.service
    local tries=0
    until grep -q server /var/lib/garage/stub.log || [ "$tries" -ge 50 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
    run systemctl is-active garage.service
    [ "$output" = active ]
    grep -qx "garage -c /etc/garage.toml server" /var/lib/garage/stub.log
    run systemctl is-active keel-garage-repair.timer
    [ "$output" = active ]

    systemctl stop garage.service
    run systemctl is-active keel-garage-repair.timer
    [ "$output" = inactive ]
    rm -f /etc/garage.toml
}

# ---------------------------------------------------------------- the repair

@test "the repair does nothing while the node has no quorum" {
    install_stub
    install -m 0640 -o root -g garage /dev/null /etc/garage.toml
    health_answers 503
    run systemctl start keel-garage-repair.service
    [ "$status" -eq 0 ]
    run grep -c repair /var/lib/garage/stub.log
    [ "$output" = 0 ]
    run systemctl show -p Result --value keel-garage-repair.service
    [ "$output" = success ]
    rm -f /etc/garage.toml
}

@test "the repair does nothing when Garage does not answer" {
    install_stub
    install -m 0640 -o root -g garage /dev/null /etc/garage.toml
    run systemctl start keel-garage-repair.service
    [ "$status" -eq 0 ]
    run grep -c repair /var/lib/garage/stub.log
    [ "$output" = 0 ]
    rm -f /etc/garage.toml
}

@test "on a healthy node the repair runs tables then blocks as garage" {
    install_stub
    install -m 0640 -o root -g garage /dev/null /etc/garage.toml
    health_answers 200
    run systemctl start keel-garage-repair.service
    [ "$status" -eq 0 ]
    run cat /var/lib/garage/stub.log
    echo "$output"
    [ "${lines[0]}" = "garage -c /etc/garage.toml repair --yes tables" ]
    [ "${lines[1]}" = "garage -c /etc/garage.toml repair --yes blocks" ]
    [ "${#lines[@]}" -eq 2 ]
    rm -f /etc/garage.toml
}

@test "the timer runs once a day, spread over the zones" {
    local timer=/usr/lib/systemd/system/keel-garage-repair.timer
    grep -qx "OnCalendar=daily" "$timer"
    grep -q "^RandomizedDelaySec=" "$timer"
    grep -qx "PartOf=garage.service" "$timer"
    run ! grep -q "^\[Install\]" "$timer"
}

# ------------------------------------------------------------------ the purge

@test "a purge keeps the objects and their owner" {
    echo object > /var/lib/garage/data/block
    chown garage:garage /var/lib/garage/data/block
    rm -f /usr/bin/garage
    dpkg --purge keel-overlay-garage
    run dpkg-query -W -f '${db:Status-Status}' keel-overlay-garage
    [ "$output" != installed ]
    [ -f /var/lib/garage/data/block ]
    run getent passwd garage
    [ "$status" -eq 0 ]
    [ ! -e /usr/lib/systemd/system/garage.service ]
}
