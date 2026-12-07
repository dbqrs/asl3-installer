#!/usr/bin/env bash
# ASL3 PC installer/recovery for LMDE 7 or Debian 13 (amd64).
# Uses the official Debian 13 repository. Requires a normally booted systemd OS.
# Backups cover selected configuration files, NOT a complete system rollback.
# ASL's packages manage the appliance's services, firewall and OS branding.
# Local certificate policy: 3650 days. A dpkg diversion keeps ASL's helper
# behind a local wrapper so package upgrades cannot reset the lifetime.
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive
umask 077

CERT=/etc/ssl/certs/ssl-cert-snakeoil.pem
KEY=/etc/ssl/private/ssl-cert-snakeoil.key
CERT_DAYS=3650
SCRIPT_VERSION=2026.12.07.3
CERT_HELPER=/usr/sbin/asl3-self-signed-cert
CERT_VENDOR=/usr/sbin/asl3-self-signed-cert.asl3-vendor
REPO_URL=https://repo.allstarlink.org/public/asl-apt-repos.deb13_all.deb
SERVICES=(apache2.service allmon3.service asterisk.service firewalld.service
          cockpit.socket avahi-daemon.service)
CHECK_UNITS=("${SERVICES[@]}" fallback-ap.timer)
APT=(apt-get --no-remove -o DPkg::Lock::Timeout=120
     -o Dpkg::Use-Pty=0
     -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
WORK='' BACKUP='' LOG='' PAIR_UPDATE=0
PHASE=starting RUN_SINCE='' SNAPSHOT_NUMBER=0
declare -a NAMES=()

log() { printf '[%(%Y-%m-%dT%H:%M:%S%z)T] [INFO] %s\n' -1 "$*"; }
warn() { printf '[%(%Y-%m-%dT%H:%M:%S%z)T] [WARN] %s\n' -1 "$*" >&2; }
die() {
    printf '[ERROR] %s\n' "$*" >&2
    if [[ -n $LOG ]]; then on_error 1 "${BASH_LINENO[0]:-unknown}" "guard: $*"; fi
    exit 1
}

phase() { PHASE=$1; log "PHASE: $PHASE"; }

run_cmd() {
    local rc start=$SECONDS rendered
    printf -v rendered '%q ' "$@"
    log "RUN: $rendered"
    if "$@"; then
        log "EXIT: 0; elapsed $((SECONDS - start))s"
    else
        rc=$?
        warn "EXIT: $rc; elapsed $((SECONDS - start))s; command: $rendered"
        return "$rc"
    fi
}

usage() {
    cat <<'EOF'
Usage: sudo bash install-asl3-lmde7.sh [--name DNS-NAME]...

Installs ASL3 PC or repairs a partial installation on LMDE 7 / Debian 13.
The host's short name, short-name.local and full name are included in TLS.
--name adds another DNS name; it does not change the machine's hostname.
Self-signed certificates use 3650 days; existing shorter ones are replaced.
A local dpkg diversion applies that lifetime to ASL's certificate helper too.
Logs include timestamped commands, exit codes and diagnostics before retries.
Run from a local terminal or SSH. Appliance installation restarts services.
EOF
}

valid_dns() {
    local name=$1 label
    local -a labels=()
    [[ ${#name} -le 253 && $name != *..* && $name != .* && $name != *. ]] || return 1
    IFS=. read -r -a labels <<< "$name"
    ((${#labels[@]})) || return 1
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && $label =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || return 1
    done
}

while (($#)); do
    case $1 in
        --name)
            (($# >= 2)) || die '--name requires a DNS name.'
            n=${2,,}; n=${n%.}
            valid_dns "$n" || die "Invalid DNS name: $2"
            NAMES+=("$n"); shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
done
((EUID == 0)) || die "Run this script with sudo bash, or as root."

diagnostics() {
    local unit path
    log "DIAGNOSTICS: phase=$PHASE; current=$(date --iso-8601=seconds)"
    if command -v apache2ctl >/dev/null; then
        apache2ctl configtest || true
        apache2ctl -S || true
        if [[ -r /var/log/apache2/error.log ]]; then tail -n 70 /var/log/apache2/error.log; fi
    fi
    for unit in "${CHECK_UNITS[@]}"; do
        log "UNIT: $unit"
        systemctl show "$unit" -p LoadState -p ActiveState -p SubState -p Result \
            -p UnitFileState -p FragmentPath -p ExecMainCode -p ExecMainStatus \
            -p NRestarts -p StartLimitBurst -p StartLimitIntervalUSec || true
        systemctl status "$unit" --no-pager -l || true
        journalctl -b -u "$unit" --since "${RUN_SINCE:-today}" -n 150 \
            --no-pager -o short-iso-precise || true
    done
    log 'FIREWALL: package files and service definitions'
    for path in /etc/firewalld/services/{echolink,iax2,rtcm}.xml \
        /usr/lib/firewalld/services/{echolink,iax2,rtcm}.xml \
        /etc/firewalld/zones/allstarlink.xml /usr/lib/firewalld/zones/allstarlink.xml; do
        if [[ -f $path ]]; then
            ls -l -- "$path"
            sha256sum -- "$path"
            dpkg-query -S "$path" || true
        else
            log "Missing: $path"
        fi
    done
    if command -v firewall-cmd >/dev/null; then
        firewall-cmd --state || true
        if systemctl is-active --quiet firewalld.service; then
            firewall-cmd --check-config || true
            firewall-cmd --get-active-zones || true
        else
            firewall-offline-cmd --check-config || true
        fi
    fi
    systemctl --failed --no-pager || true
    if command -v ss >/dev/null; then ss -ltnp || true; fi
    dpkg-query -W -f='${binary:Package} ${Version} ${Status}\n' \
        asl3 asl3-appliance asl3-appliance-pc apache2 firewalld allmon3 || true
    dpkg --audit || true
}

capture_diagnostics() {
    local reason=$1 path
    SNAPSHOT_NUMBER=$((SNAPSHOT_NUMBER + 1))
    path="$BACKUP/diagnostics-$SNAPSHOT_NUMBER-$reason.txt"
    log "Saving diagnostics: $path"
    # Each read is best-effort. A diagnostic failure must not stop recovery.
    diagnostics > "$path" 2>&1 || true
    cat "$path" || true
    mkdir -p "$BACKUP/maintainer-scripts" || true
    for path in /var/lib/dpkg/info/asl3-appliance{,-pc}.postinst; do
        if [[ -f $path ]]; then cp -a -- "$path" "$BACKUP/maintainer-scripts/" || true; fi
    done
    return 0
}

restore_pair() {
    local path saved
    for path in "$CERT" "$KEY"; do
        saved="$BACKUP/before-certificate-replacement$path"
        if [[ -e $saved ]]; then
            cp -a --remove-destination -- "$saved" "$path" || return 1
        else
            rm -f -- "$path" || return 1
        fi
    done
}

cleanup() {
    local rc=$?
    trap - EXIT
    if ((PAIR_UPDATE)); then
        warn 'Certificate installation was interrupted; restoring the previous pair.'
        restore_pair || warn "Restore failed. The previous files are in $BACKUP."
    fi
    [[ -z $WORK ]] || rm -rf -- "$WORK"
    exit "$rc"
}

on_error() {
    local rc=$1 line=$2 command_text=${3:-unknown}
    trap - ERR
    set +e
    warn "Installation stopped: phase=$PHASE; line=$line; exit=$rc; command=$command_text"
    warn "Call stack: ${FUNCNAME[*]}"
    capture_diagnostics final-failure
    warn "Log: $LOG"
    warn "Selected configuration backups: $BACKUP"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

preflight() {
    local debian_version codename
    [[ -d /run/systemd/system ]] || die 'Boot the installed OS normally; live images/chroots are not supported.'
    [[ $(ps -p 1 -o comm=) == systemd ]] || die 'systemd must be PID 1.'
    command -v apt-get >/dev/null || die 'APT is required.'
    command -v flock >/dev/null || die 'flock is required (util-linux package).'
    exec 9>/run/lock/asl3-lmde7-installer.lock
    flock -n 9 || die 'Another copy of this installer is running.'
    [[ $(dpkg --print-architecture) == amd64 ]] || die 'This PC installer supports amd64 only.'
    debian_version=$(cat /etc/debian_version)
    # shellcheck disable=SC1091
    codename=$(. /etc/os-release; printf '%s' "${DEBIAN_CODENAME:-${VERSION_CODENAME:-}}")
    case $debian_version in
        13|13.*) ;;
        *) [[ $codename == trixie ]] || die "Requires LMDE 7 / Debian 13; found Debian base $debian_version." ;;
    esac
    systemctl show -p Version --value >/dev/null
    [[ ! -L $CERT && ! -L $KEY ]] || die 'The snakeoil paths are symlinks. Configure custom TLS paths manually.'
    WORK=$(mktemp -d /var/tmp/asl3-installer.XXXXXXXX)
    BACKUP=$(mktemp -d /var/backups/asl3-install-XXXXXXXX)
    LOG="$BACKUP/install.log"
    exec > >(tee -a "$LOG") 2>&1
    RUN_SINCE=$(date '+%Y-%m-%d %H:%M:%S')
    trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR
    log "Installer version: $SCRIPT_VERSION"
    sha256sum -- "${BASH_SOURCE[0]}"
    log "Configuration backup and log: $BACKUP"
    # shellcheck disable=SC1091
    log "System: $(. /etc/os-release; printf '%s' "$PRETTY_NAME")"
    log 'The official appliance packages will manage services, firewall and branding.'
    uname -a
    timedatectl show -p Timezone -p NTPSynchronized -p TimeUSec || true
    df -h / /var /tmp
}

backup_configs() {
    local path
    mkdir -p "$BACKUP/original"
    for path in /etc/apache2 /etc/ssl/certs/ssl-cert-snakeoil.pem \
        /etc/ssl/private/ssl-cert-snakeoil.key /etc/cockpit /etc/firewalld \
        /etc/ufw /etc/avahi /etc/asl-web-ui /etc/allmon3 /etc/asterisk \
        /etc/apt/sources.list /etc/apt/sources.list.d /etc/apt/preferences.d \
        /etc/motd /etc/os-release /usr/lib/os-release /etc/adduser.conf \
        /usr/lib/firewalld/services/{echolink,iax2,rtcm}.xml \
        "$CERT_HELPER" "$CERT_VENDOR"; do
        if [[ -e $path || -L $path ]]; then cp -a --parents -- "$path" "$BACKUP/original/"; fi
    done
    dpkg-query -W > "$BACKUP/packages-before.txt"
    systemctl list-unit-files --no-pager > "$BACKUP/units-before.txt"
    systemctl --failed --no-pager > "$BACKUP/failed-before.txt"
    dpkg-divert --list > "$BACKUP/diversions-before.txt"
}

install_certificate_policy() {
    local owner target
    owner=$(dpkg-divert --listpackage "$CERT_HELPER")
    target=$(dpkg-divert --truename "$CERT_HELPER")
    if [[ -n $owner ]]; then
        [[ $owner == LOCAL && $target == "$CERT_VENDOR" ]] ||
            die 'The ASL certificate helper already has a different diversion. Resolve it before continuing.'
        [[ ! -e $CERT_HELPER ]] || grep -qFx '# ASL3 local 3650-day certificate policy' "$CERT_HELPER" ||
            die "The diverted certificate helper is not this installer's wrapper."
    else
        [[ ! -e $CERT_VENDOR && ! -L $CERT_VENDOR ]] || die "Unexpected existing file: $CERT_VENDOR"
    fi
    [[ ! -L $CERT_HELPER && ! -L $CERT_VENDOR ]] || die 'Certificate helper paths must not be symlinks.'
    cat > "$WORK/cert-wrapper" <<'WRAPPER'
#!/usr/bin/env bash
# ASL3 local 3650-day certificate policy
# The package-managed helper is retained at .asl3-vendor and updated by dpkg.
# Execute a private temporary copy with only its lifetime policy adjusted.
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077
vendor=/usr/sbin/asl3-self-signed-cert.asl3-vendor
days=@CERT_DAYS@
[[ -r $vendor ]] || { echo "ASL certificate helper is missing: $vendor" >&2; exit 3; }
[[ $(grep -Ec '^DAYS=[0-9]+$' "$vendor" || true) == 1 ]] || {
    echo 'ASL certificate helper format changed; review the local certificate policy wrapper.' >&2
    exit 3
}
work=$(mktemp -d /tmp/asl3-cert-policy.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
sed -E "s/^DAYS=[0-9]+$/DAYS=$days/; s/Apple allows at most/local policy allows at most/g" \
    "$vendor" > "$work/asl3-self-signed-cert"
/usr/bin/bash "$work/asl3-self-signed-cert" "$@"
WRAPPER
    sed -i "s/@CERT_DAYS@/$CERT_DAYS/" "$WORK/cert-wrapper"
    bash -n "$WORK/cert-wrapper"
    if [[ -z $owner ]]; then
        dpkg-divert --local --add --rename --divert "$CERT_VENDOR" "$CERT_HELPER"
    fi
    install -o root -g root -m 755 "$WORK/cert-wrapper" "$CERT_HELPER"
    log "Installed the persistent $CERT_DAYS-day ASL certificate policy."
}

host_names() {
    local host short fqdn
    host=$(hostname); host=${host,,}; host=${host%.}
    valid_dns "$host" || die "Invalid system hostname: $host"
    short=${host%%.*}
    fqdn=$(hostname -f 2>/dev/null || true); fqdn=${fqdn,,}; fqdn=${fqdn%.}
    NAMES=("$short.local" "$short" "$host" "${NAMES[@]}")
    if [[ -n $fqdn ]] && valid_dns "$fqdn"; then NAMES+=("$fqdn"); fi
    mapfile -t NAMES < <(printf '%s\n' "${NAMES[@]}" | awk '!seen[$0]++')
}

# Check parseability, private-key integrity, key match, validity dates,
# explicit SAN/EKU, TLS server purpose, and every requested DNS name.
validate_pair() {
    local cert=$1 key=$2 cert_hash key_hash start end now name sans eku
    [[ -s $cert && -s $key ]] || return 1
    openssl x509 -in "$cert" -noout >/dev/null 2>&1 || return 1
    openssl pkey -in "$key" -passin pass: -check -noout >/dev/null 2>&1 || return 1
    cert_hash=$(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null |
        openssl pkey -pubin -outform DER 2>/dev/null | openssl dgst -sha256) || return 1
    key_hash=$(openssl pkey -in "$key" -passin pass: -pubout -outform DER 2>/dev/null |
        openssl dgst -sha256) || return 1
    [[ $cert_hash == "$key_hash" ]] || return 1
    start=$(openssl x509 -in "$cert" -noout -startdate) || return 1
    end=$(openssl x509 -in "$cert" -noout -enddate) || return 1
    start=$(date -d "${start#*=}" +%s) || return 1
    end=$(date -d "${end#*=}" +%s) || return 1
    now=$(date +%s) || return 1
    ((start <= now && end - now > 30 * 86400)) || return 1
    sans=$(openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null) || return 1
    [[ $sans == *DNS:* ]] || return 1
    eku=$(openssl x509 -in "$cert" -noout -ext extendedKeyUsage 2>/dev/null) || return 1
    [[ $eku == *'TLS Web Server Authentication'* ]] || return 1
    for name in "${NAMES[@]}"; do
        openssl x509 -in "$cert" -noout -checkhost "$name" >/dev/null 2>&1 || return 1
    done
    openssl verify -no-CApath -no-CAstore -partial_chain -CAfile "$cert" -purpose sslserver \
        "$cert" >/dev/null 2>&1 || return 1
    # Apply the local self-signed lifetime policy only to self-issued certs.
    if self_issued "$cert"; then
        # Require the requested lifetime so rerunning upgrades an old 825-day pair.
        ((end - start == CERT_DAYS * 86400)) || return 1
        openssl verify -no-CApath -no-CAstore -CAfile "$cert" -check_ss_sig \
            "$cert" >/dev/null 2>&1 || return 1
    fi
}

self_issued() {
    local subject issuer
    subject=$(openssl x509 -in "$1" -noout -subject -nameopt RFC2253 2>/dev/null) || return 1
    issuer=$(openssl x509 -in "$1" -noout -issuer -nameopt RFC2253 2>/dev/null) || return 1
    [[ ${subject#subject=} == "${issuer#issuer=}" ]]
}

ensure_certificate() {
    local san entry old group=root path
    if validate_pair "$CERT" "$KEY"; then
        if getent group ssl-cert >/dev/null; then group=ssl-cert; fi
        chown "root:$group" "$KEY"
        chmod 640 "$KEY"
        chown root:root "$CERT"
        chmod 644 "$CERT"
        log 'Existing TLS certificate and private key passed validation.'
        return
    fi
    if [[ -s $CERT ]] && openssl x509 -in "$CERT" -noout >/dev/null 2>&1 && ! self_issued "$CERT"; then
        die 'The existing CA-issued certificate failed validation. Repair it manually; it will not be replaced.'
    fi
    log "Creating a validated self-signed TLS certificate ($CERT_DAYS days)."
    san=$(printf 'DNS:%s\n' "${NAMES[@]}" | paste -sd, -)
    # Retain usable names/IP addresses from the old self-signed certificate.
    old=$(openssl x509 -in "$CERT" -noout -ext subjectAltName 2>/dev/null || true)
    while IFS= read -r entry; do
        entry=${entry#"${entry%%[![:space:]]*}"}
        case $entry in
            DNS:*) valid_dns "${entry#DNS:}" && san+=",$entry" ;;
            'IP Address:'*)
                entry=${entry#IP Address:}
                [[ $entry =~ ^[0-9a-fA-F:.]+$ ]] && san+=",IP:$entry" ;;
        esac
        :
    done < <(printf '%s\n' "$old" | tail -n +2 | tr ',' '\n')
    openssl req -x509 -newkey rsa:2048 -noenc -sha256 -days "$CERT_DAYS" \
        -keyout "$WORK/new.key" -out "$WORK/new.pem" \
        -subj "/CN=${NAMES[0]}" \
        -addext "subjectAltName=$san" \
        -addext 'basicConstraints=critical,CA:FALSE' \
        -addext 'keyUsage=critical,digitalSignature,keyEncipherment' \
        -addext 'extendedKeyUsage=serverAuth'
    validate_pair "$WORK/new.pem" "$WORK/new.key" || die 'The staged TLS pair failed validation.'
    mkdir -p "$BACKUP/before-certificate-replacement" /etc/ssl/certs /etc/ssl/private
    for path in "$CERT" "$KEY"; do
        if [[ -e $path ]]; then cp -a --parents -- "$path" "$BACKUP/before-certificate-replacement/"; fi
    done
    if getent group ssl-cert >/dev/null; then group=ssl-cert; fi
    PAIR_UPDATE=1
    install -o root -g "$group" -m 640 "$WORK/new.key" "$KEY"
    install -o root -g root -m 644 "$WORK/new.pem" "$CERT"
    validate_pair "$CERT" "$KEY" || die 'Installed TLS pair failed validation.'
    PAIR_UPDATE=0
}

prepare_services() {
    local unit state active result
    run_cmd systemctl daemon-reload
    # fallback-ap.timer is optional and may not have been loaded or configured
    # yet. Reset only the required services, and only instantiated units.
    for unit in "${SERVICES[@]}"; do
        state=$(systemctl show -p LoadState --value "$unit")
        [[ $state != masked ]] || die "$unit is masked. Determine why before unmasking it."
        if [[ $state == not-found || -z $state ]]; then
            log "Skipping $unit: not installed/loaded yet."
            continue
        fi
        active=$(systemctl show -p ActiveState --value "$unit")
        result=$(systemctl show -p Result --value "$unit")
        log "Preparing $unit: load=$state active=$active result=${result:-none}"
        if [[ $active == inactive && $result != start-limit-hit ]]; then
            log "Skipping reset for inactive $unit."
            continue
        fi
        if run_cmd systemctl reset-failed "$unit"; then continue; fi
        # systemd may garbage-collect an inactive unit between show and reset.
        active=$(systemctl show -p ActiveState --value "$unit")
        result=$(systemctl show -p Result --value "$unit")
        [[ $active == inactive && $result != start-limit-hit ]] || die "Cannot reset $unit; see the command error above."
        log "$unit became inactive/unloaded before reset; continuing."
    done
    if command -v apache2ctl >/dev/null && [[ -f /etc/apache2/apache2.conf ]]; then
        run_cmd apache2ctl configtest
    fi
}

seed_firewall_definitions() {
    local deb service source destination
    local -a packages=()
    log 'Preparing stock service definitions required by the packaged AllStarLink firewall zone.'
    mkdir -p "$WORK/firewall-download" "$WORK/firewall-payload" "$BACKUP/firewall-seeded"
    # APT verifies this download against its authenticated repository metadata.
    # Download/extract only: no maintainer scripts run at this stage.
    (
        cd "$WORK/firewall-download"
        run_cmd apt-get -o APT::Sandbox::User=root download asl3-appliance
    )
    packages=("$WORK/firewall-download/"*.deb)
    [[ ${#packages[@]} == 1 && -f ${packages[0]} ]] || die 'Expected one downloaded ASL appliance package.'
    deb=${packages[0]}
    [[ $(dpkg-deb -f "$deb" Package) == asl3-appliance ]] || die 'Unexpected firewall source package.'
    dpkg-deb -f "$deb" Package Version > "$BACKUP/firewall-source-package.txt"
    sha256sum "$deb" >> "$BACKUP/firewall-source-package.txt"
    cat "$BACKUP/firewall-source-package.txt"
    run_cmd dpkg-deb -x "$deb" "$WORK/firewall-payload"
    # ASL 3.0.3 puts its stock zone in /usr/lib but its service conffiles in
    # /etc. During installation firewalld may start before those conffiles are
    # activated. Its stock-only fallback also cannot use /etc definitions.
    # Seed the SAME package definitions beside the stock zone, without changing
    # ports or replacing local overrides.
    for service in echolink iax2 rtcm; do
        destination="/usr/lib/firewalld/services/$service.xml"
        if [[ -e $destination || -L $destination ]]; then
            log "Keeping existing stock definition: $destination"
            continue
        fi
        source="$WORK/firewall-payload/usr/lib/firewalld/services/$service.xml"
        if [[ ! -f $source ]]; then source="$WORK/firewall-payload/etc/firewalld/services/$service.xml"; fi
        [[ -f $source ]] || die "The ASL package has no definition for $service; review the package before proceeding."
        install -d -m 755 /usr/lib/firewalld/services
        run_cmd install -o root -g root -m 644 "$source" "$destination"
        cp -a -- "$source" "$BACKUP/firewall-seeded/$service.xml"
        printf '%s\n' "$destination" >> "$BACKUP/newly-created-files.txt"
        sha256sum "$destination"
    done
}

check_firewall_config() {
    if ! command -v firewall-offline-cmd >/dev/null; then
        log 'firewalld is not installed yet; configuration validation will run after installation.'
        return
    fi
    if systemctl is-active --quiet firewalld.service; then
        run_cmd firewall-cmd --check-config
    else
        run_cmd firewall-offline-cmd --check-config
    fi
}

configure_pending() {
    if run_cmd dpkg --debug=2 --configure -a; then return; fi
    capture_diagnostics pending-configuration
    warn 'Pending package configuration failed; clearing service start counters before one retry.'
    prepare_services
    check_firewall_config
    run_cmd dpkg --debug=2 --configure -a
}

install_prerequisites() {
    local pkg
    local -a missing=()
    log 'Updating package indexes from the existing OS repositories.'
    run_cmd "${APT[@]}" update
    for pkg in openssl ca-certificates ssl-cert wget iproute2; do
        if [[ $(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true) != 'install ok installed' ]]; then
            missing+=("$pkg")
        fi
    done
    ((${#missing[@]})) || return 0
    log "Installing prerequisites: ${missing[*]}"
    if run_cmd "${APT[@]}" install -y --no-install-recommends "${missing[@]}"; then return; fi
    # APT may have unpacked the prerequisites but encountered a pre-existing
    # half-configured ASL package. Repair TLS/start limits before one retry.
    command -v openssl >/dev/null || die 'OpenSSL could not be installed; inspect the APT error above.'
    warn 'Prerequisite installation failed; attempting one package recovery.'
    capture_diagnostics prerequisite-failure
    ensure_certificate
    prepare_services
    run_cmd "${APT[@]}" --fix-broken install -y
    run_cmd "${APT[@]}" install -y --no-install-recommends "${missing[@]}"
}

setup_repository() {
    log 'Installing the official AllStarLink Debian 13 repository definition.'
    run_cmd wget --https-only --no-verbose --output-file=/dev/stdout \
        --timeout=30 --tries=3 -O "$WORK/asl-repos.deb" "$REPO_URL"
    [[ $(dpkg-deb -f "$WORK/asl-repos.deb" Package) == asl-apt-repos ]] || die 'Unexpected repository package.'
    [[ $(dpkg-deb -f "$WORK/asl-repos.deb" Version) == *deb13* ]] || die 'Wrong Debian repository package.'
    run_cmd dpkg --force-confdef --force-confold -i "$WORK/asl-repos.deb"
    run_cmd "${APT[@]}" update
    apt-cache policy asl3-appliance-pc asl3-appliance > "$BACKUP/asl-package-policy.txt"
    cat "$BACKUP/asl-package-policy.txt"
}

install_appliance() {
    prepare_services
    check_firewall_config
    log 'Completing pending package configuration.'
    configure_pending
    run_cmd "${APT[@]}" --fix-broken install -y
    log 'Installing ASL3 PC appliance.'
    if run_cmd "${APT[@]}" install -y asl3-appliance-pc; then return; fi
    capture_diagnostics appliance-install-failure
    warn 'ASL installation failed; validating TLS and clearing service start limits before one retry.'
    ensure_certificate
    prepare_services
    check_firewall_config
    configure_pending
    run_cmd "${APT[@]}" --fix-broken install -y
    run_cmd "${APT[@]}" install -y asl3-appliance-pc
}

verify_installation() {
    local unit pkg
    validate_pair "$CERT" "$KEY" || die 'Final TLS validation failed.'
    run_cmd apache2ctl configtest
    check_firewall_config
    # The package's helper synchronizes its managed Cockpit certificate too.
    if [[ -x /usr/sbin/asl3-self-signed-cert ]]; then
        run_cmd /usr/sbin/asl3-self-signed-cert --if-needed
    fi
    validate_pair "$CERT" "$KEY" || die 'TLS validation failed after the ASL certificate helper.'
    run_cmd systemctl reload-or-restart apache2.service
    for unit in "${SERVICES[@]}"; do
        run_cmd systemctl start "$unit"
        run_cmd systemctl is-active --quiet "$unit"
    done
    for pkg in asl3-appliance asl3-appliance-pc; do
        [[ $(dpkg-query -W -f='${Status}' "$pkg") == 'install ok installed' ]] || die "$pkg is not configured."
    done
    dpkg --audit > "$BACKUP/dpkg-audit-after.txt"
    [[ ! -s $BACKUP/dpkg-audit-after.txt ]] || die 'Some packages remain unconfigured; see dpkg-audit-after.txt.'
    log 'ASL3 PC installation completed; TLS, package configuration and required services passed checks.'
    openssl x509 -in "$CERT" -noout -subject -issuer -dates -fingerprint -sha256
    log "Next: sudo asl-menu"
    log "Log: $LOG"
    log "Selected configuration backups: $BACKUP"
}

main() {
    preflight
    phase 'configuration backup'
    backup_configs
    host_names
    phase 'certificate policy'
    install_certificate_policy
    # On a previous failed install, fix TLS BEFORE APT can retry postinst.
    if command -v openssl >/dev/null; then ensure_certificate; fi
    phase 'prerequisite installation'
    install_prerequisites
    ensure_certificate
    phase 'repository setup'
    setup_repository
    phase 'firewall service definitions'
    seed_firewall_definitions
    phase 'appliance installation and recovery'
    install_appliance
    phase 'final verification'
    verify_installation
}

main
