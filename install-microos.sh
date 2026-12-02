#!/usr/bin/env bash
# Install only from Hetzner Cloud Rescue; see README.md before running.
set -Eeuo pipefail
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077

host=microos-hetzner
image=openSUSE-MicroOS.aarch64-ContainerHost-OpenStack-Cloud.qcow2
image_dir=https://download.opensuse.org/ports/aarch64/tumbleweed/appliances
url=$image_dir/$image
key_url=https://download.opensuse.org/distribution/leap/16.0/repo/oss/repodata/repomd.xml.key
fingerprint=AD485664E901B867051AB15F35A2F86E29B700A4
imds=http://169.254.169.254/hetzner/v1/metadata
esp_guid=c12a7328-f81f-11d2-ba4b-00a0c93ec93b
mode=install disk_arg='' key_file='' pin='' reinstall=0
work='' phase=preflight writing=0
declare -a mounts=()

say() { printf '[%(%FT%TZ)T] %s\n' -1 "$*" >&2; }
export TZ=UTC
die() { say "ERROR ($phase): $*"; exit 1; }
usage() {
    cat <<'EOF'
Uso: install-microos.sh [--check | --verify-image] [--sha256 HEX]
                        [--disk /dev/...] [--keys authorized_keys] [--hostname NAME] [--reinstall]
  --check         Comprueba Rescue, disco, claves e imagen oficial; no escribe.
  --verify-image  Comprueba descarga, firma y formato fuera de Rescue; no usa discos.
  --disk          Designa el disco principal cuando la detección no es inequívoca.
  --keys          Archivo adicional de claves públicas de administradores (no privadas).
  --hostname      Hostname corto del sistema nuevo (por defecto: microos-hetzner).
  --sha256        Exige, además de la firma, un SHA-256 previamente revisado.
  --reinstall     Permite reinstalar sobre una ROOT Btrfs; exige confirmación igualmente.
EOF
}
while (($#)); do
    case $1 in
        --disk|--keys|--sha256|--hostname)
            (($# >= 2)) && [[ -n $2 && $2 != --* ]] || die "Falta valor para $1"
            case $1 in
                --disk) disk_arg=$2;;
                --keys) key_file=$2;;
                --sha256) pin=${2,,};;
                --hostname) host=$2;;
            esac
            shift 2;;
        --check|--verify-image)
            [[ $mode == install ]] || die 'Elige un único modo'
            mode=${1#--}; shift;;
        --reinstall) reinstall=1; shift;;
        --help|-h) usage; exit 0;;
        *) die "Opción desconocida: $1";;
    esac
done
[[ -z $pin || $pin =~ ^[0-9a-f]{64}$ ]] || die 'SHA-256 inválido'
[[ $host =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die 'Hostname corto inválido'
if [[ $mode == verify-image ]]; then
    [[ -z $disk_arg && -z $key_file && $reinstall == 0 && $host == microos-hetzner ]] ||
        die 'Opciones de instalación incompatibles con --verify-image'
fi

cleanup() {
    local rc=$? i bad=0
    trap - EXIT
    set +e
    for ((i=${#mounts[@]}-1;i>=0;i--)); do
        umount "${mounts[i]}" || bad=1
    done
    if ((bad)); then
        say "No se desmontó todo; inspecciona $work antes de reiniciar"
        rc=1
    elif [[ -n $work ]]; then
        rm -rf -- "$work"
    fi
    if ((rc && writing)); then
        say 'El disco pudo quedar parcialmente instalado. NO reinicies a ciegas: sigue Recuperación en README.md.'
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'say "Comando fallido: fase $phase, línea $LINENO, código $?."' ERR
trap 'exit 130' INT
trap 'exit 143' TERM HUP

require() {
    local tool
    for tool; do command -v "$tool" >/dev/null || die "Falta $tool; consulta las dependencias del README."; done
}
require curl gpg awk sha256sum qemu-img python3 tee
if [[ $mode != verify-image ]]; then
    ((EUID == 0)) || die 'Se requiere root en Rescue'
    require flock lsblk findmnt readlink wipefs blockdev blkid sgdisk sfdisk growpart partprobe \
        udevadm btrfs mount umount file chroot ssh-keygen install swapon
    python3 -c 'import yaml' || die 'Falta python3-yaml'
    [[ $(uname -m) == aarch64 ]] || die 'Rescue no es AArch64'
    [[ -d /sys/firmware/efi ]] || die 'Rescue no arrancó en UEFI'
    grep -Eq '^ID="?debian"?$' /etc/os-release || die 'No es el Rescue Debian previsto'
    case $(findmnt -nro FSTYPE --target /) in
        tmpfs|ramfs|rootfs|overlay|nfs|nfs4|squashfs) ;;
        *) die 'La raíz de Rescue no parece un sistema live';;
    esac
    [[ $(cat /sys/class/dmi/id/sys_vendor) == Hetzner ]] || die 'SMBIOS no identifica a Hetzner'
    instance=$(curl -q -fsS --noproxy '*' --connect-timeout 4 --max-time 10 "$imds/instance-id")
    [[ $instance =~ ^[0-9]+$ && $instance == "$(cat /sys/class/dmi/id/product_serial)" ]] ||
        die 'IMDS no coincide con el identificador de instancia SMBIOS'
    metadata=$(curl -q -fsS --noproxy '*' --connect-timeout 4 --max-time 10 "$imds")
    network_config=$(printf '%s\n' "$metadata" | python3 -c '
import ipaddress as ip, sys, yaml
try:
    m = yaml.safe_load(sys.stdin)
    if str(m["instance-id"]) != sys.argv[1]:
        raise ValueError()
    ipv4 = ip.IPv4Address(m["public-ipv4"])
    net = m["network-config"]
    if net["version"] != 1:
        raise ValueError()
    found = False
    for nic in net["config"]:
        subnets = nic.get("subnets", [])
        for s in subnets:
            if not s.get("type") and s.get("address"):
                version = ip.ip_interface(s["address"]).version
                s["type"] = "static6" if version == 6 else "static"
        if nic.get("type") != "physical" or not any(
            s.get("type") == "dhcp4" or
            (s.get("type") == "dhcp" and s.get("ipv4", not s.get("ipv6", False)))
            for s in subnets
        ):
            continue
        for s in subnets:
            if s.get("type") in {"static", "static6"} and ":" in str(s.get("address", "")) and s.get("gateway"):
                ipv6 = ip.IPv6Interface(s["address"])
                gateway = ip.IPv6Address(s["gateway"])
                print(f"IMDS: IPv4 DHCP {ipv4}; IPv6 estática {ipv6}, gateway {gateway}.", file=sys.stderr)
                found = True
    if found:
        sys.stdout.write(yaml.safe_dump({"network": net}, sort_keys=False))
        sys.exit(0)
except (AttributeError, KeyError, TypeError, ValueError, yaml.YAMLError):
    pass
sys.exit("IMDS no contiene la configuración IPv4 DHCP + IPv6 estática esperada.")
' "$instance")
    unset metadata
    exec 9>/run/lock/shirudo-microos.lock
    flock -n 9 || die 'Ya hay un instalador en ejecución'
    log=$(mktemp /var/log/install-microos.XXXXXXXX.log)
    exec > >(tee -a "$log") 2>&1
    say "Log (cópialo fuera de Rescue): $log"
fi
work=$(mktemp -d /var/tmp/shirudo-microos.XXXXXXXX)

volume() {
    local entry model
    model=$(lsblk -dnro MODEL "$1") || die "No se pudo identificar $1"
    [[ ${model,,} != *volume* ]] || return 0
    for entry in /dev/disk/by-id/*Hetzner*Volume* /dev/disk/by-id/*HC_Volume*; do
        [[ -L $entry && $(readlink -f -- "$entry") == "$1" ]] && return 0
    done
    return 1
}
idle_disk() {
    local node type mm
    local tree swaps
    tree=$(lsblk -nrpo NAME,TYPE,MAJ:MIN "$disk") || die 'No se pudo inspeccionar el disco'
    swaps=$(swapon --show=NAME --noheadings --raw) || die 'No se pudo comprobar swap'
    [[ -n $tree ]] || die 'Disco no visible'
    while read -r node type mm; do
        [[ $type == disk || $type == part ]] || die "Dependencia activa $node ($type)"
        if awk -v id="$mm" '$3==id {present=1} END {exit !present}' /proc/self/mountinfo ||
            grep -Fxq -- "$node" <<< "$swaps" ||
            compgen -G "/sys/dev/block/$mm/holders/*" >/dev/null; then
            die "Dispositivo en uso: $node"
        fi
    done <<< "$tree"
    local mountpoints
    mountpoints=$(lsblk -nro MOUNTPOINTS "$disk") || die 'No se pudieron comprobar los puntos de montaje'
    [[ -z $mountpoints ]] || die 'Hay particiones montadas'
}
disk_identity() {
    local mm seq
    mm=$(lsblk -dnro MAJ:MIN "$disk") || return
    [[ -n $mm ]] || return 1
    seq=$(cat "/sys/dev/block/$mm/diskseq") || return
    printf '%s:%s:%s\n' "$mm" "$seq" "$(blockdev --getsize64 "$disk")"
}
partition_of_type() {
    local tree node type value
    tree=$(lsblk -nrpo NAME,TYPE,PARTTYPE "$disk") || return
    while read -r node type value; do
        [[ $type == part && ${value,,} == "$1" ]] && printf '%s\n' "$node"
    done <<< "$tree"
    return 0
}
root_partitions() {
    local tree node type
    tree=$(lsblk -nrpo NAME,TYPE "$disk") || return
    while read -r node type; do
        if [[ $type == part && $(blkid -p -s TYPE -o value "$node" 2>/dev/null || :) == btrfs &&
                $(blkid -p -s LABEL -o value "$node" 2>/dev/null || :) == ROOT ]]; then
            printf '%s\n' "$node"
        fi
    done <<< "$tree"
    return 0
}
mnt() {
    local target=${!#}
    mount "$@" || return
    mounts+=("$target")
}
unmount_all() {
    local i
    for ((i=${#mounts[@]}-1;i>=0;i--)); do
        umount "${mounts[i]}"
        unset 'mounts[i]'
    done
}

if [[ $mode != verify-image ]]; then
    if [[ -z $disk_arg ]]; then
        listing=$(lsblk -dnrpo NAME,TYPE,RO,RM)
        mapfile -t disks < <(awk '$2=="disk" && $3==0 && $4==0 {print $1}' <<< "$listing")
        candidates=()
        for dev in "${disks[@]}"; do if ! volume "$dev"; then candidates+=("$dev"); fi; done
        ((${#candidates[@]} == 1)) || die 'Disco ambiguo: desconecta Volumes o indica --disk tras revisar lsblk'
        disk=${candidates[0]}
    else
        [[ $disk_arg == /dev/* ]] || die 'Especifica un nodo bajo /dev'
        disk=$(readlink -e -- "$disk_arg")
    fi
    [[ -b $disk && $(lsblk -dnro TYPE,RO,RM "$disk") == 'disk 0 0' ]] || die 'El destino no es un disco completo escribible'
    ! volume "$disk" || die 'El destino es un Hetzner Volume'
    [[ $(blockdev --getss "$disk") == 512 ]] || die 'El appliance requiere sectores lógicos de 512 bytes'
    disk_bytes=$(blockdev --getsize64 "$disk")
    ((disk_bytes >= 38000000000 && disk_bytes <= 44000000000)) || die 'Tamaño fuera del rango de un CAX11 de 40 GB'
    identity=$(disk_identity)
    idle_disk
    lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MODEL,MOUNTPOINTS "$disk"
    mkdir "$work/top" "$work/root" "$work/efi"
    found_root=$(root_partitions)
    if [[ -n $found_root && $reinstall == 0 ]]; then
        if [[ $found_root != *$'\n'* ]] &&
            mnt -t btrfs -o ro,rescue=nologreplay,subvolid=5 "$found_root" "$work/top"; then
            for installed_state in "$work/top/@/var/lib/"{hetzner-microos,shirudo-microos}; do
                marker="$installed_state/install.complete"
                if [[ -f $marker ]] && grep -Fxq "instance=$instance" "$marker"; then
                    say 'Instalación ya preparada en esta instancia. No se toca el disco.'
                    if [[ -s $installed_state/known_hosts ]]; then cat "$installed_state/known_hosts"; fi
                    exit 0
                fi
            done
        fi
        die 'Se encontró una raíz ROOT Btrfs previa sin marcador de esta instancia. Revisa/recupera; --reinstall solo tras backup.'
    fi

    : > "$work/authorized_keys"
    if [[ -s /root/.ssh/authorized_keys ]]; then
        cat /root/.ssh/authorized_keys >> "$work/authorized_keys"
        printf '\n' >> "$work/authorized_keys"
    fi
    if [[ -n $key_file ]]; then
        [[ -f $key_file && -r $key_file ]] || die 'Archivo --keys no legible'
        cat -- "$key_file" >> "$work/authorized_keys"
        printf '\n' >> "$work/authorized_keys"
    fi
    grep -Eq 'BEGIN .*PRIVATE KEY' "$work/authorized_keys" && die 'No se admiten claves privadas'
    awk 'NF && $1 !~ /^#/ && !seen[$0]++' "$work/authorized_keys" > "$work/keys.clean"
    ssh-keygen -lf "$work/keys.clean" >/dev/null || die 'Se requiere al menos una clave pública SSH válida'
fi

phase=verificación
fetch() {
    curl -q --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL \
        --connect-timeout 15 --max-time 1800 --retry 2 -o "$2" "$1"
}
# Resolve the published alias once. The rolling alias's signature and checksum
# can lag its image; versioned filenames keep all three requests coherent.
effective=$(curl -q --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSIL \
    --connect-timeout 15 --max-time 60 --retry 2 -o /dev/null -w '%{url_effective}' "$url")
target=${effective%%\?*}
target=${target##*/}
if [[ $target =~ ^openSUSE-MicroOS\.aarch64-[0-9]+\.[0-9]+\.[0-9]+-ContainerHost-OpenStack-Cloud-Snapshot[0-9]{8}\.qcow2$ ]]; then
    image=$target
    url=$image_dir/$image
elif [[ $target != "$image" ]]; then
    die 'El enlace oficial resuelve a un nombre de appliance inesperado'
fi
say "Appliance seleccionado: $image"
mkdir -m 0700 "$work/gpg"
gpg_local() { gpg --no-options --batch --homedir "$work/gpg" --no-auto-key-retrieve "$@"; }
fetch "$key_url" "$work/key"
gpg_local --import "$work/key"
gpg_local --list-keys --with-colons "$fingerprint" > "$work/keys.gpg"
awk -F: -v fpr="$fingerprint" '$1=="pub"{p=1; next} p && $1=="fpr"{p=0; if($10==fpr)ok=1} END{exit !ok}' \
    "$work/keys.gpg" || die 'No coincide la huella primaria openSUSE'
# Solo se importa la clave anclada en un segundo llavero, no otros firmantes del endpoint.
gpg_local --export "$fingerprint" > "$work/trusted.gpg"
mkdir -m 0700 "$work/verify"
fetch "$url.sha256" "$work/checksum"
fetch "$url.sha256.asc" "$work/signature"
gpg --no-options --batch --homedir "$work/verify" --no-default-keyring \
    --keyring "$work/trusted.gpg" --no-auto-key-retrieve --status-fd 1 \
    --verify "$work/signature" "$work/checksum" > "$work/gpg-status"
awk -v fpr="$fingerprint" '
    $1=="[GNUPG:]" && $2 ~ /^(EXPSIG|EXPKEYSIG|REVKEYSIG|KEYEXPIRED|SIGEXPIRED|BADSIG|ERRSIG)$/ {bad=1}
    $1=="[GNUPG:]" && $2=="VALIDSIG" && $NF==fpr {ok=1}
    END {exit !ok || bad}' "$work/gpg-status" || die 'Firma no válida o fuera de su vigencia'
digest=$(awk -v name="$image" '
    NF==2 && length($1)==64 && $1 !~ /[^0-9a-fA-F]/ && ($2==name || $2=="*"name) {n++; if(n==1) sum=tolower($1)}
    END {if(n!=1)exit 1; print sum}' "$work/checksum") || die 'Manifiesto SHA-256 inesperado'
[[ -z $pin || $digest == "$pin" ]] || die 'El snapshot publicado no coincide con --sha256'
fetch "$url" "$work/$image"
(cd "$work"; printf '%s  %s\n' "$digest" "$image" | sha256sum --strict -c -)
qemu-img info -f qcow2 --output=json "$work/$image" > "$work/image.json"
virt=$(python3 - "$work/image.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    i = json.load(f)
data = i.get("format-specific", {}).get("data", {})
if (i["format"] != "qcow2" or i.get("backing-filename") or i.get("full-backing-filename")
        or data.get("data-file") or data.get("corrupt") or i.get("encrypted")):
    raise SystemExit("QCOW2 no autónomo, corrupto o cifrado")
v = i["virtual-size"]
if v <= 0 or v % 512:
    raise SystemExit("Tamaño virtual inválido")
print(v)
PY
)
qemu-img check -f qcow2 "$work/$image"
say "Imagen autenticada: SHA-256 $digest; tamaño virtual $virt bytes."
[[ $mode != verify-image ]] || exit 0
((virt < disk_bytes)) || die 'La imagen no cabe con espacio para expansión'
[[ $mode != check ]] || { say 'Preflight correcto; no se escribió el disco.'; exit 0; }

phase=confirmación
[[ -t 0 ]] || die 'Se requiere una terminal interactiva'
token="BORRAR $disk $instance"
printf '\nSe perderá TODO en %s (%s bytes), instancia %s.\nEscribe exactamente: %s\n> ' \
    "$disk" "$disk_bytes" "$instance" "$token" >/dev/tty
IFS= read -r answer </dev/tty
[[ $answer == "$token" ]] || die 'Confirmación incorrecta; no se escribió el disco'
[[ $(disk_identity) == "$identity" ]] || die 'El disco cambió durante el preflight'
idle_disk

phase=escritura
writing=1
wipefs --all -- "$disk"
# -S 0 escribe también ceros dentro de toda la imagen virtual (un disco usado no es sparse).
qemu-img convert -p -S 0 -f qcow2 -O host_device "$work/$image" "$disk"
sync
sgdisk -e "$disk"
partprobe "$disk"
udevadm settle
root_dev=$(root_partitions)
esp_dev=$(partition_of_type "$esp_guid")
[[ -b $root_dev && -b $esp_dev && $(blkid -p -s TYPE -o value "$esp_dev") == vfat ]] ||
    die 'No se encontró exactamente una ROOT Btrfs y una ESP FAT en el disco escrito'
part=$(lsblk -dnro PARTN "$root_dev")
[[ $part =~ ^[1-9][0-9]*$ ]] || die 'Número de partición raíz inválido'
mnt -t vfat -o ro,nosuid,nodev,noexec "$esp_dev" "$work/efi"
for binary in BOOTAA64.EFI grub.efi; do
    file -b "$work/efi/EFI/BOOT/$binary" | grep -Eiq 'PE32\+.*(aarch64|ARM64)' ||
        die "No hay binario UEFI AArch64 válido: $binary"
done
unmount_all

phase=expansión
sfdisk --json "$disk" > "$work/layout.json"
python3 - "$work/layout.json" "$root_dev" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    t = json.load(f)["partitiontable"]
p = max(t["partitions"], key=lambda p:p["start"]+p["size"])
if t["label"] != "gpt" or p["node"] != sys.argv[2]:
    raise SystemExit("ROOT no es la última partición GPT")
PY
growpart --fudge 0 "$disk" "$part"
partprobe "$disk"
udevadm settle
sfdisk --json "$disk" > "$work/layout.json"
python3 - "$work/layout.json" "$root_dev" "$(blockdev --getsize64 "$root_dev")" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    t = json.load(f)["partitiontable"]
p = next(p for p in t["partitions"] if p["node"] == sys.argv[2])
if not (0 <= t["lastlba"] - (p["start"] + p["size"] - 1) < 2048):
    raise SystemExit("ROOT no se amplió hasta el final de GPT")
if p["size"] * t["sectorsize"] != int(sys.argv[3]):
    raise SystemExit("El kernel no registró el tamaño nuevo")
PY
mnt -t btrfs -o subvolid=5 "$root_dev" "$work/top"
btrfs filesystem resize max "$work/top"
btrfs filesystem usage "$work/top"

phase=primer-arranque
top=$work/top
sys=$work/root
mnt -t btrfs "$root_dev" "$sys"
for d in "$top/@/root" "$top/@/usr/local" "$top/@/var"; do
    btrfs subvolume show "$d" >/dev/null || die "Subvolumen inesperado: $d"
done
[[ -d $sys/etc/cloud/cloud.cfg.d && -d $sys/etc/ssh/sshd_config.d ]] || die 'La imagen cambió de layout'
[[ -x $sys/usr/bin/nmcli && -f $sys/usr/lib/systemd/system/NetworkManager.service ]] ||
    die 'NetworkManager no está disponible en la imagen'
[[ -L $sys/etc/systemd/system/multi-user.target.wants/NetworkManager.service ]] ||
    die 'NetworkManager no está habilitado en el appliance'
shopt -s nullglob
datasources=("$sys"/usr/lib/python*/site-packages/cloudinit/sources/DataSourceHetzner.py)
((${#datasources[@]} == 1)) || die 'La imagen no trae el datasource Hetzner esperado'
shopt -u nullglob
chroot "$sys" /usr/bin/busybox --list > "$work/applets"
grep -Fxq udhcpc "$work/applets" || die 'BusyBox de la imagen no trae udhcpc'
install -d -m 0755 "$top/@/usr/local/sbin"
ln -sfnT /usr/bin/busybox "$top/@/usr/local/sbin/udhcpc"
cat > "$work/cloud.cfg" <<'EOF'
datasource_list: [Hetzner]
preserve_hostname: true
disable_root: false
ssh_pwauth: false
ssh_deletekeys: false
growpart:
  mode: 'off'
resize_rootfs: false
system_info:
  network:
    dhcp_client_priority: [udhcpc]
    renderers: [network-manager]
    activators: [network-manager]
EOF
# Older Hetzner metadata (including the upstream fixture) may describe an IPv6
# subnet without a type. The installed v1 parser requires one. Use the same
# instance network-config after normalizing it, retaining all original routes.
printf '%s\n' "$network_config" >> "$work/cloud.cfg"
install -m 0644 "$work/cloud.cfg" "$sys/etc/cloud/cloud.cfg.d/99-shirudo-hetzner.cfg"
printf '%s\n' "$host" > "$work/hostname"
install -m 0644 "$work/hostname" "$sys/etc/hostname"
cat > "$work/ssh.conf" <<'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
EOF
install -m 0644 "$work/ssh.conf" "$sys/etc/ssh/sshd_config.d/00-shirudo.conf"
install -d -m 0700 "$top/@/root/.ssh"
install -m 0600 "$work/keys.clean" "$top/@/root/.ssh/authorized_keys"
ssh-keygen -q -t ed25519 -N '' -f "$work/hostkey"
install -m 0600 "$work/hostkey" "$sys/etc/ssh/ssh_host_ed25519_key"
install -m 0644 "$work/hostkey.pub" "$sys/etc/ssh/ssh_host_ed25519_key.pub"
awk -v host="$host" '{print host, $1, $2}' "$work/hostkey.pub" > "$work/known_hosts"
state=$top/@/var/lib/hetzner-microos
install -d -m 0700 "$state"
install -m 0644 "$work/known_hosts" "$state/known_hosts"
printf 'instance=%s\nsha256=%s\nhostname=%s\n' "$instance" "$digest" "$host" > "$work/complete"
install -m 0600 "$work/complete" "$state/install.pending"

# MicroOS boots with SELinux enforcing. Label modified files before the first
# boot, using the appliance policy and the paths it will see after mounting.
phase=etiquetas-SELinux
for d in root usr/local var; do
    [[ -d $sys/$d && ! -L $sys/$d ]] || die "No existe la ruta de montaje esperada: /$d"
    mnt --bind "$top/@/$d" "$sys/$d"
done
chroot "$sys" /usr/sbin/setfiles -m -F /etc/selinux/targeted/contexts/files/file_contexts \
    /etc/cloud/cloud.cfg.d/99-shirudo-hetzner.cfg /etc/hostname \
    /etc/ssh/sshd_config.d/00-shirudo.conf /etc/ssh/ssh_host_ed25519_key /etc/ssh/ssh_host_ed25519_key.pub \
    /root/.ssh /usr/local/sbin/udhcpc /var/lib/hetzner-microos
python3 - "$sys" <<'PY'
import os, sys
for name, kind in [("/root/.ssh/authorized_keys", "ssh_home_t"),
                   ("/etc/ssh/ssh_host_ed25519_key", "sshd_key_t")]:
    label = os.getxattr(sys.argv[1] + name, "security.selinux").decode().split(":")
    if len(label) < 3 or label[2] != kind:
        raise SystemExit("Etiqueta SELinux incorrecta: " + name)
PY
sync
mv -T "$state/install.pending" "$state/install.complete"
sync
unmount_all
writing=0
say 'Disco preparado. Guarda esta línea known_hosts y el log fuera de Rescue antes de reiniciar:'
cat "$work/known_hosts"
say 'No se reinició ni se comprobó acceso SSH remoto. Sigue el README para la prueba de aceptación.'
