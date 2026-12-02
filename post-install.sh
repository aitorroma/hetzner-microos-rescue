#!/usr/bin/env bash
# Checks after boot. Only explicit options create canaries or run a test container.
set -Eeuo pipefail
export LC_ALL=C TZ=UTC PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077
state=/var/lib/hetzner-microos
if [[ ! -f $state/install.complete && -f /var/lib/shirudo-microos/install.complete ]]; then
    state=/var/lib/shirudo-microos  # Compatibility with lab installs before public release
fi
manifest=$state/persistence.sha256
paths=(/etc/microos-persistence-probe "$state/data-probe" /srv/microos-persistence-probe)
persist='' image='' require_ssh=0
agents=()
failures=0 skipped=0
tmp='' probe='' unit=''

usage() {
    cat <<'EOF'
Uso: post-install.sh [--require-ssh] [--seed-persistence | --check-persistence]
                     [--image registro/repositorio@sha256:HEX] [--agent nombre.service]...
  Sin opciones: valida el sistema, sin actualizar ni reiniciar.
  --require-ssh: exige que la comprobación se ejecute en una sesión SSH.
  --seed-persistence: crea canarios no destructivos en /etc, /var/lib y /srv.
  --check-persistence: compara esos canarios con los hashes iniciales.
  --image: ejecuta un Quadlet temporal con una imagen ARM64 local ya verificada.
  --agent: comprueba la unidad de un agente ya instalado, sin acceder a secretos.
EOF
}
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
while (($#)); do
    case $1 in
        --help|-h) usage; exit 0;;
        --require-ssh) require_ssh=1; shift;;
        --seed-persistence|--check-persistence)
            [[ -z $persist ]] || die 'Elige una sola operación de persistencia'
            persist=$1; shift;;
        --image|--agent)
            (($# >= 2)) && [[ -n $2 && $2 != --* ]] || die "Falta valor para $1"
            if [[ $1 == --image ]]; then image=$2; else agents+=("$2"); fi
            shift 2;;
        *) die "Opción desconocida: $1";;
    esac
done
[[ -z $image || $image =~ ^[a-zA-Z0-9._:-]+/[a-z0-9._/-]+@sha256:[a-f0-9]{64}$ ]] ||
    die 'Usa una referencia OCI completa con digest SHA-256'
for agent in "${agents[@]}"; do
    [[ $agent =~ ^[A-Za-z0-9_.@-]+\.service$ && $agent != -* ]] || die "Nombre de unidad inválido: $agent"
done
((EUID == 0)) || die 'Ejecuta como root en el MicroOS instalado'
[[ $(uname -m) == aarch64 ]] || die 'No es AArch64'
grep -Eq '^ID="?opensuse-microos"?$' /etc/os-release || die 'No es openSUSE MicroOS'
if [[ ! -f $state/install.complete ]] || ! grep -Fxq "hostname=$(hostname)" "$state/install.complete"; then
    die 'Hostname o marcador de instalación inesperados (no ejecutes esto en Rescue)'
fi

log=$(mktemp /var/log/post-install-microos.XXXXXXXX.log)
exec > >(tee -a "$log") 2>&1
printf '[%(%FT%TZ)T] Log: %s\n' -1 "$log"
exec 9>/run/lock/shirudo-microos-post.lock
flock -n 9 || die 'Ya hay una comprobación en ejecución'
cleanup() {
    local rc=$?
    trap - EXIT
    set +e
    if [[ -n $probe ]]; then
        systemctl stop "$unit" >/dev/null 2>&1 || :
        systemctl reset-failed "$unit" >/dev/null 2>&1 || :
        rm -f -- "$probe" && systemctl daemon-reload || rc=1
    fi
    if [[ -n $tmp ]]; then rm -rf -- "$tmp" || rc=1; fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
trap 'printf "Comando inesperadamente fallido: línea %s, código %s.\n" "$LINENO" "$?" >&2' ERR
tmp=$(mktemp -d /run/shirudo-post.XXXXXXXX)

check() {
    local desc=$1
    shift
    printf '\n-- %s --\n' "$desc"
    if "$@"; then printf 'OK: %s\n' "$desc"; else printf 'FALLO: %s\n' "$desc"; failures=$((failures+1)); fi
}
skip() {
    printf 'PENDIENTE: %s\n' "$*"
    skipped=$((skipped+1))
}

cloud() {
    timeout 240 cloud-init status --wait --long || return
    cloud-init query v1.cloud_name | grep -Fxq hetzner || return
    local id
    id=$(cloud-init query v1.instance_id) || return
    grep -Fx "instance=$id" "$state/install.complete"
}
network() {
    local interfaces iface uuid v4method v6method
    ip -brief address show scope global || return
    ip -4 route show default || return
    ip -6 route show default || return
    ip -4 route get 192.0.2.1 || return
    ip -6 route get 2001:db8::1 || return
    systemctl is-active NetworkManager.service || return
    # Verify a DHCP lease and a manual IPv6 profile, not just a link-local address.
    interfaces=$(ip -4 route show default) || return
    iface=$(awk '{for(i=1;i<NF;i++) if ($i=="dev"){print $(i+1);exit}}' <<< "$interfaces")
    [[ -n $iface ]] || return 1
    uuid=$(nmcli -g GENERAL.CON-UUID device show "$iface") || return
    [[ $uuid =~ ^[a-f0-9-]{36}$ ]] || return 1
    v4method=$(nmcli -g ipv4.method connection show uuid "$uuid") || return
    v6method=$(nmcli -g ipv6.method connection show uuid "$uuid") || return
    [[ $v4method == auto && $v6method == manual ]] || return 1
    nmcli -g DHCP4.OPTION device show "$iface" | grep -Ei '(^|[|,[:space:]])ip_address[[:space:]]*=' >/dev/null || return
    [[ -n $(ip -o -6 addr show dev "$iface" scope global) ]]
}
ssh_policy() {
    local config
    config=$(sshd -T) || return
    grep -Eiq '^permitrootlogin (prohibit-password|without-password)$' <<< "$config" &&
        grep -Fixq 'passwordauthentication no' <<< "$config" &&
        grep -Fixq 'kbdinteractiveauthentication no' <<< "$config" &&
        grep -Fixq 'pubkeyauthentication yes' <<< "$config" &&
        ssh-keygen -lf /root/.ssh/authorized_keys >/dev/null &&
        { systemctl is-active sshd.service || systemctl is-active sshd.socket; }
}
filesystem() {
    local opts actual btrfs_bytes dev kernel_bytes
    opts=$(findmnt -nro OPTIONS --target /) || return
    [[ ,$opts, == *,ro,* && $(findmnt -nro FSTYPE --target /) == btrfs ]] || return 1
    actual=$(btrfs filesystem show --raw /) || return
    read -r btrfs_bytes dev < <(awk '$1=="devid" && $2==1 && $3=="size" {print $4,$8}' <<< "$actual") || return
    [[ $btrfs_bytes =~ ^[0-9]+$ && -b $dev ]] || return 1
    kernel_bytes=$(blockdev --getsize64 "$dev") || return
    ((btrfs_bytes >= 37000000000 && btrfs_bytes <= kernel_bytes && kernel_bytes-btrfs_bytes < 1048576)) || return 1
    findmnt /boot/efi || return
    [[ -s /boot/efi/EFI/BOOT/BOOTAA64.EFI ]] || return 1
    findmnt --target /etc || return
    btrfs filesystem usage /
}
health() {
    local journal
    systemctl show health-checker.service -p ActiveState -p SubState -p Result -p ExecMainStatus
    journal=$(journalctl -b -u health-checker.service --no-pager -n 40) || return
    printf '%s\n' "$journal"
    if grep -Fq 'Read-only file system' <<< "$journal" && grep -Fq grubenv <<< "$journal"; then
        skip 'Rollback automático no validado: health-checker no pudo escribir grubenv; revisa el bootloader antes de inyectar un fallo'
    fi
    systemctl is-active health-checker.service &&
        [[ $(systemctl show -p Result --value health-checker.service) == success ]]
}
podman_info() {
    podman version || return
    [[ $(podman info --format '{{.Host.CgroupsVersion}}') == v2 ]]
}
quadlet_fixture() {
    printf '[Service]\nType=oneshot\nRemainAfterExit=yes\nTimeoutStartSec=45\n'
    printf '[Container]\nImage=%s\nPull=never\nNetwork=none\nReadOnly=true\nDropCapability=ALL\nNoNewPrivileges=true\n' "$1"
    printf 'Entrypoint=/bin/sh\nExec=-ec "uname -m | grep -Fx aarch64"\n'
}
quadlet_generator() {
    local generator=/usr/lib/systemd/system-generators/podman-system-generator
    [[ -x $generator ]] || return 1
    quadlet_fixture localhost/shirudo/quadlet-probe:never > "$tmp/shirudoprobe.container" || return
    QUADLET_UNIT_DIRS="$tmp" "$generator" --dryrun > "$tmp/generated" || return
    grep -E '^ExecStart=.*podman .*run' "$tmp/generated"
}
quadlet_run() {
    local run_dir=/run/containers/systemd name candidate arch
    arch=$(podman image inspect --format '{{.Architecture}}' "$image") || return
    [[ $arch == arm64 ]] || return 1
    mkdir -p -- "$run_dir" || return
    name="shirudoprobe$(cat /proc/sys/kernel/random/uuid | tr -d -)" || return
    candidate="$run_dir/$name.container"
    (set -o noclobber; : > "$candidate") || return
    probe=$candidate unit=$name.service
    quadlet_fixture "$image" > "$probe" || return
    systemctl daemon-reload || return
    [[ $(systemctl show -p SourcePath --value "$unit") == "$probe" ]] || return 1
    systemctl start "$unit" || { journalctl -b -u "$unit" --no-pager -n 25; return 1; }
    systemctl show "$unit" -p ActiveState -p Result -p ExecMainStatus
    [[ $(systemctl show -p Result --value "$unit") == success &&
       $(systemctl show -p ExecMainStatus --value "$unit") == 0 ]]
}
seed() {
    local nonce path
    if [[ -f $manifest ]]; then sha256sum --strict -c "$manifest"; return; fi
    for path in "${paths[@]}"; do
        [[ ! -e $path && ! -L $path && -w ${path%/*} ]] || { printf 'Canario previo o ruta no escribible: %s\n' "$path"; return 1; }
    done
    nonce=$(cat /proc/sys/kernel/random/uuid) || return
    for path in "${paths[@]}"; do
        (set -o noclobber; printf 'shirudo-probe %s\n' "$nonce" > "$path") || return
    done
    (set -o noclobber; sha256sum "${paths[@]}" > "$manifest") || return
    sha256sum --strict -c "$manifest"
}
agent_status() {
    systemctl show "$1" -p LoadState -p ActiveState -p SubState -p Result || return
    [[ $(systemctl show -p LoadState --value "$1") == loaded ]] && systemctl is-active "$1"
}
enforcing() { [[ $(getenforce) == Enforcing ]]; }

check 'Arranque UEFI' test -d /sys/firmware/efi
check 'SELinux enforcing' enforcing
check 'Btrfs expandido, raíz RO y ESP ARM64' filesystem
check 'cloud-init finalizado con datasource Hetzner e ID esperado' cloud
check 'IPv4 DHCP + IPv6 estática y rutas' network
check 'sshd y autenticación solo por claves' ssh_policy
if [[ -n ${SSH_CONNECTION:-} ]]; then
    printf 'OK: esta ejecución entró por SSH (valida también la otra familia de red desde el cliente).\n'
elif ((require_ssh)); then
    check 'Sesión SSH externa requerida' false
else
    skip 'SSH externo; ejecuta el mismo chequeo desde tu equipo por IPv4 e IPv6'
fi
check 'transactional-update disponible (sin preparar actualización)' transactional-update --version
check 'Estado del temporizador transactional-update' systemctl list-timers --all transactional-update.timer
check 'Snapper lista snapshots de root' snapper -c root list
check 'Subvolumen Btrfs activo' btrfs subvolume show /
check 'Subvolumen Btrfs default' btrfs subvolume get-default /
check 'health-checker de este arranque (no se re-ejecuta)' health
check 'Podman local con cgroup v2' podman_info
check 'Generación de servicio Quadlet en seco' quadlet_generator
if [[ -n $image ]]; then
    check 'Podman + Quadlet ejecutado por systemd con imagen local ARM64' quadlet_run
else
    skip 'Ejecución real del contenedor: indica --image después de verificar/cargar una imagen ARM64'
fi

case $persist in
    --seed-persistence)
        ((failures == 0)) || die 'Corrige las comprobaciones fallidas antes de crear canarios'
        check 'Canarios de configuración y datos sembrados' seed;;
    --check-persistence)
        check 'Canarios intactos' sha256sum --strict -c "$manifest";;
    *) skip 'Persistencia tras actualizar/rollback; requiere sembrar y volver a comprobar';;
esac
if ((${#agents[@]})); then
    for agent in "${agents[@]}"; do check "Unidad $agent" agent_status "$agent"; done
    skip 'Telemetría y comportamiento transaccional de los agentes: verifica también en sus controladores'
else
    skip 'Agentes de monitorización: no se indicaron unidades'
fi
printf '\nResultado: %d fallo(s), %d comprobación(es) pendiente(s). Log: %s\n' "$failures" "$skipped" "$log"
if ((failures)); then exit 1; fi
