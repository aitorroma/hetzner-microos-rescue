# openSUSE MicroOS en Hetzner CAX11 mediante Rescue

Instala el appliance oficial **MicroOS Container Host OpenStack-Cloud para AArch64**, desde Hetzner Rescue, en el disco local de 40 GB. MicroOS es *rolling release*: «última estable» significa aquí el snapshot publicado en el canal oficial de Tumbleweed para ese appliance, no una ISO, un build de Factory ni una versión LTS. El nombre «OpenStack-Cloud» identifica el formato de imagen; en el primer arranque se usará el datasource **Hetzner**, no OpenStack.

**La instalación borra el disco local.** No instala Kubernetes, Packer, Terraform, Aptly ni agentes. No arranca el sistema ni reinicia el servidor por su cuenta. Haz la primera prueba en un CAX11 prescindible antes de alojar el repositorio o enrolar agentes.

## 1. Preparar Rescue

1. Verifica que el CAX11 tiene **Primary IPv4 y Primary IPv6** y que tu equipo tiene acceso por ambas familias. Autoriza SSH/TCP 22 en el firewall de Hetzner solo desde tus orígenes administrativos. Revisa el *user data* original de la instancia: el datasource nativo puede ejecutarlo; usa una instancia sin *user data* de aprovisionamiento ajeno. El hostname del SO se fija con `--hostname` (por defecto, `microos-hetzner`). Si quieres que también coincida en el inventario, cambia el nombre en Hetzner Console.
2. Si el disco contiene algo que deba sobrevivir, guarda una copia externa y exporta las entradas `authorized_keys` que quieras conservar. No exportes claves privadas al Rescue. Desconecta los **Volumes** durante la primera instalación. Un snapshot local Btrfs no respalda el disco que se va a sobrescribir.
3. En Hetzner Console, activa [Rescue & power cycle](https://docs.hetzner.com/cloud/servers/getting-started/rescue-system/) y elige una clave SSH administrativa. Entra como `root` usando un fichero `known_hosts` **separado** para Rescue. Si aparece una clave nueva, confírmala por un canal de confianza, por ejemplo comparando la huella con `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` desde la consola del proveedor si tienes acceso a ella. Copia `install-microos.sh` al Rescue mediante esa sesión.

Instala los auxiliares **en Rescue**, no en MicroOS:

```bash
apt-get update
apt-get install --no-install-recommends ca-certificates curl gnupg qemu-utils \
  gdisk fdisk parted cloud-guest-utils btrfs-progs udev util-linux mount file \
  openssh-client python3 python3-yaml
lsblk -o NAME,PATH,SIZE,TYPE,FSTYPE,LABEL,MODEL,SERIAL,MOUNTPOINTS
df -h /var/tmp
```

Hace falta sitio en `/var/tmp` de Rescue para el QCOW2 comprimido (unos 539 MiB en la imagen inspeccionada, más margen); no hay copia RAW de 24 GiB en RAM. No uses un directorio respaldado por el disco de destino. El script comprueba Debian live, AArch64, UEFI, SMBIOS/IMDS de Hetzner, DHCPv4 e IPv6 estática en el *network-config* de metadata, y el disco local completo. No presupone `/dev/sda`; si varios dispositivos cumplen los criterios, usa `--disk /dev/...` **solo** tras verificar modelo, serie y tamaño.

## 2. Verificar e instalar

```bash
# En Rescue: inspecciona el disco y autentica la imagen; no toca el disco.
./install-microos.sh --check

# Usa el digest que acaba de mostrar el preflight para que no cambie
# el snapshot entre la revisión y la instalación.
read -r -p 'SHA-256 del preflight: ' DIGEST
./install-microos.sh --hostname microos-hetzner --sha256 "$DIGEST"
```

Añade `--keys /root/authorized_keys-adicionales` a ambas llamadas si quieres conservar claves de un sistema anterior o la sesión Rescue no tiene tu clave. Se copian las entradas de `/root/.ssh/authorized_keys` **del Rescue**, más el fichero indicado; no se recorren ni montan sistemas antiguos para importarlas. Cloud-init podrá añadir las claves del proyecto entregadas en metadata. La política de SSH permite root **solo con llave**; no se instala una contraseña de recuperación.

Como alternativa, `./install-microos.sh --verify-image` comprueba desde cualquier arquitectura con Bash, curl, GnuPG, Python y `qemu-img`; no abre discos. Si el enlace oficial redirige a un nombre de snapshot concreto, usa ese mismo nombre para el QCOW2, el manifiesto y la firma. Así evita mezclar una imagen nueva con un manifiesto del alias aún sin actualizar. Valida en un llavero aislado:

- La firma separada `.sha256.asc` **sobre el manifiesto**, con la huella primaria openSUSE fija `AD485664E901B867051AB15F35A2F86E29B700A4`. La confianza no depende del *web of trust* local. El aviso GnuPG de que la clave no está certificada localmente no reemplaza la comprobación de la huella.
- El SHA-256 del QCOW2, el formato autónomo y `qemu-img check`. `--sha256` autentica adicionalmente **qué** snapshot quieres aceptar; no es una URL de versiones antiguas. Si el alias cambia mientras descargas, repite el preflight. Una rotación de clave requiere verificar la nueva huella por fuentes oficiales y cambiar el pin tras revisión; nunca desactives la firma.

Solo después, escribe exactamente `BORRAR <disco> <id-instancia>` en la TTY. Se volverá a comprobar identidad y uso del dispositivo antes de escribir. Tras convertir QCOW2 al dispositivo, el script conserva la ESP oficial y verifica **`EFI/BOOT/BOOTAA64.EFI` y `grub.efi` AArch64**; no necesita inventar una entrada NVRAM ni reinstalar GRUB. Reubica la GPT secundaria, amplía primero la última partición y después Btrfs, conserva los subvolúmenes y desactiva la expansión redundante por cloud-init. No es un borrado seguro de todo el contenido físico anterior.

El bootstrap selecciona NetworkManager y configura IPv4 por DHCP y la IPv6 estática con la ruta que anuncia **esa instancia** en IMDS. Guarda su `network-config` de forma explícita en cloud-init: el renderer de la imagen inspeccionada falla si una subred estática no trae `type`, como ocurre en el fixture de Hetzner, y el instalador normaliza ese campo cuando falta. Sigue usando el datasource nativo para identidad, claves y *user data*. El fichero de red queda ligado a la instancia y su MAC/IPv6: **no es una plantilla para clonar**. Si reasignas la IPv6 o cambias de NIC, actualiza esa configuración antes del siguiente arranque o desde Rescue.

Usa `udhcpc` de BusyBox para la DHCP **efímera de cloud-init**, no como cliente permanente de NetworkManager. Es el ajuste de [Kube-Hetzner](https://github.com/mysticaltech/terraform-hcloud-kube-hetzner/blob/17e4746de8c49ffd9b6825643345d7231d48c9c4/packer-template/hcloud-microos-snapshots.pkr.hcl): con el appliance inspeccionado, la combinación de cloud-init y `dhcpcd` puede quedarse esperando tras obtener la concesión. También se provisionan y etiquetan con la política SELinux de la imagen las claves SSH y archivos de bootstrap; no se deshabilita SELinux.

Repetir el instalador no sobrescribe una instalación marcada como completa para el mismo ID. Una partición `ROOT` Btrfs sin marcador dispara revisión, no reparación automática. `--reinstall` permite **volver a borrar**, no reanudar; exige copia y confirmación de nuevo. El marcador indica que el disco se preparó, **no** que arrancó o que se comprobó SSH. Guarda fuera de Rescue el log `/var/log/install-microos.*.log` y la línea pública `microos-hetzner ssh-ed25519 …` que imprime el script. Reinicia manualmente cuando la consola no tenga otro arranque Rescue programado.

## 3. Aceptación por SSH, IPv4 e IPv6

Desde tu equipo, guarda la línea pública exacta en `./microos-hetzner.known_hosts`. No la obtengas con `ssh-keyscan` de un servidor aún no verificado ni uses `StrictHostKeyChecking=no`. Si usaste otro hostname, sustituye también `microos-hetzner` en el ejemplo. Sustituye las direcciones siguientes por las reales. Para IPv6 usa la dirección de **host** confirmada por consola/metadata (no el prefijo /64).

```bash
V4=203.0.113.10
V6=2001:db8:1::1
opts=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes
      -o HostKeyAlias=microos-hetzner -o HostKeyAlgorithms=ssh-ed25519
      -o GlobalKnownHostsFile=/dev/null -o "UserKnownHostsFile=$PWD/microos-hetzner.known_hosts")

ssh -4 "${opts[@]}" "root@$V4" 'bash -s -- --require-ssh' < ./post-install.sh
ssh -6 "${opts[@]}" "root@$V6" 'bash -s -- --require-ssh' < ./post-install.sh
```

Si quieres forzar una identidad cliente, añade `-i RUTA_A_TU_CLAVE` y `-o IdentitiesOnly=yes` a `opts`, sin copiar la clave al servidor. Ambos comandos deben acabar con código 0 y demostrar autenticación real con la llave de host fijada. El script comprueba que la sesión llega por SSH, la identidad de cloud-init, enlaces/rutas y métodos DHCPv4/IPv6 de NetworkManager, raíz Btrfs expandida y RO, ESP y SELinux, Snapper, estado de health-checker, Podman y generación de Quadlet. Cualquier fallo devuelve código no cero; lo que no se prueba se marca **PENDIENTE**. Los logs se guardan en `/var/log/post-install-microos.*.log`.

Para prueba de ejecución real con Quadlet, carga previamente **una imagen OCI ARM64 de tu confianza, por digest y verificada por tu política de firma**, que incluya `/bin/sh`, `uname` y `grep`. Pon su referencia completa `registro/repositorio@sha256:…` en `OCI`. El test no descarga, no publica puertos, no pasa volúmenes del host y elimina la unidad temporal.

```bash
read -r -p 'Referencia OCI local verificada: ' OCI
./post-install.sh --image "$OCI"
```

## 4. Prueba transaccional y de persistencia

Hazlo en un nodo aislado, con consola abierta, snapshot/backup externo y sin publicaciones en curso. Anota y pausa temporalmente el timer de actualizaciones si estaba activo, espera a que acaben trabajos de actualización y comprueba que raíz activa y *default* coinciden. No ejecutes `zypper` directamente sobre el host. Copia `post-install.sh` a `/root` o sigue enviándolo desde el cliente.

1. Ejecuta `./post-install.sh --seed-persistence`. Comprueba los canarios en `/etc`, `/var/lib` y `/srv`, y guarda una copia externa de `/var/lib/hetzner-microos/persistence.sha256`. Registra por separado el número de snapshot **activo** de `snapper -c root list` y el subvolumen de `btrfs subvolume show /`; no confundas ID Btrfs con número Snapper.
2. Antes de probar un `transactional-update dup` real, demuestra el mecanismo de forma reproducible. Confirma que el archivo de prueba no existe y prepara un cambio efectivamente inmutable:

   ```bash
   test ! -e /usr/share/microos-transaction-probe &&
     transactional-update run touch /usr/share/microos-transaction-probe &&
     test ! -e /usr/share/microos-transaction-probe
   snapper -c root list
   btrfs subvolume get-default /
   ```

   Si hubo error o no queda un snapshot nuevo listo para arrancar, **no reinicies**. Si todo es correcto, reinicia, repite SSH por IPv4 e IPv6, comprueba `test -f /usr/share/microos-transaction-probe` y ejecuta `./post-install.sh --check-persistence`. Revisa `journalctl -b -u health-checker.service`. Repite después con `transactional-update dup` en ventana de mantenimiento; si no hay actualizaciones se puede quedar sin snapshot nuevo y no demuestra un cambio.
3. Haz rollback manual al número base anotado, no a un ID de Btrfs ni a un número de ejemplo. Después de un rollback correcto, reinicia y verifica que el subvolumen arrancado es el esperado, desapareció la sonda de `/usr/share`, siguen las claves, SSH y los canarios, y health-checker marca el arranque sano:

   ```bash
   read -r -p 'Número de snapshot base de Snapper: ' BASE
   [[ $BASE =~ ^[1-9][0-9]*$ ]] && transactional-update rollback "$BASE"
   # Reinicia manualmente solo tras el éxito del comando anterior.
   ```

4. **Rollback automático: solo en un CAX11 descartable, instalado con su propio IMDS.** Si el log muestra que health-checker no puede escribir `grubenv`, no inyectes un fallo hasta haber revisado la integración del bootloader. Establece un arranque bueno y registra su snapshot. Instala el siguiente plugin de prueba en el directorio que usa [health-checker](https://github.com/openSUSE/health-checker). Su fallo queda condicionado a un archivo que solo existe en el snapshot candidato; en la base debe devolver 0. No reinicies ni invoques directamente `health-checker.service` para probarlo desde una sesión de producción.

   ```bash
   test ! -e /usr/share/microos-health-fail || exit 1
   install -d -m 0755 /usr/local/libexec/health-checker
   (set -o noclobber; cat > /usr/local/libexec/health-checker/microos-probe.sh <<'EOF'
   #!/bin/sh
   if [ "$1" = check ] && [ -f /usr/share/microos-health-fail ]; then
       exit 1
   fi
   exit 0
   EOF
   ) &&
     chmod 0755 /usr/local/libexec/health-checker/microos-probe.sh &&
     restorecon -v /usr/local/libexec/health-checker /usr/local/libexec/health-checker/microos-probe.sh &&
     /usr/local/libexec/health-checker/microos-probe.sh check &&
     transactional-update run touch /usr/share/microos-health-fail
   ```

   Confirma el éxito y el snapshot objetivo, reinicia desde la consola y deja actuar el *boot assessment*. Los reintentos dependen de la versión y del bootloader; no fuerces otro reinicio mientras evalúa. Guarda la evidencia de **fallo en candidato, cambio de snapshot y arranque sano en base** con `journalctl --list-boots`, `journalctl -b -1 -u health-checker.service` (ajusta el boot si hay varios reintentos), `snapper -c root list` y `btrfs subvolume show /`. Si se queda en emergencia, usa el snapshot conocido desde GRUB o Rescue. Retira **solo** `/usr/local/libexec/health-checker/microos-probe.sh` al acabar y no selecciones el candidato fallido.

Restaura el estado anterior del timer tras las pruebas. **Rollback del SO no significa rollback de datos.** `/var`, `/srv`, `/root` y `/usr/local` se montan por separado y no retroceden con el snapshot raíz. `/etc` tiene semántica de snapshot/merge: no presupongas que cambios hechos exclusivamente en un snapshot nuevo sigan visibles al volver a uno anterior. Si difiere el canario de `/etc`, registra qué snapshot lo creó; no lo resiembres para ocultar el resultado. Conserva configuración recuperable fuera del host y copia los datos de forma independiente.

### Agentes externos

Este proyecto no instala agentes ni servicios de aplicación. Si ya tienes un agente de monitorización, puedes añadir `--agent NOMBRE.service` a `post-install.sh` para comprobar la unidad sin volcar entornos ni secretos. La compatibilidad con MicroOS requiere validar el inventario, la telemetría y la persistencia tras reinicios. No habilites autoparcheo si el agente no utiliza el mecanismo de actualizaciones transaccionales.

## 5. Recuperación desde Rescue

- **El instalador falló antes de confirmar:** no se escribió el disco. Guarda el error y corrige la causa. **Falló después de confirmar:** no asumas que el disco arranca. Conserva el log y vuelve a entrar en Rescue si lo perdiste. Si hay datos sin copia, no uses `--reinstall` mientras intentas rescatarlos.
- **Arranca pero SSH no responde:** primero consola, IP/firewall, cloud-init y NetworkManager. Si falló solo una familia, conserva la sesión funcional y no reinicies la red a ciegas. En un sistema arrancado, revisa `cloud-init status --long`, `ip -br address`, `ip -4 route`, `ip -6 route`, `nmcli device status` y `sshd -T`. No publiques el contenido de *user data*, llaves ni logs sin depurar.
- **No arranca o no hay acceso:** reactiva Rescue desde la consola. Determina las particiones con `lsblk -o PATH,SIZE,TYPE,FSTYPE,LABEL,PARTTYPE`. Usa los nodos **exactos** del disco local para la raíz Btrfs y la ESP FAT, no los ejemplos de otra VM:

  ```bash
  read -r -p 'Partición ROOT Btrfs: ' ROOT
  read -r -p 'Partición ESP FAT: ' ESP
  mkdir -p /mnt/microos-{top,root,efi}
  mount -t btrfs -o ro,rescue=nologreplay,subvolid=5 "$ROOT" /mnt/microos-top
  mount -t btrfs -o ro,rescue=nologreplay "$ROOT" /mnt/microos-root
  mount -t vfat -o ro "$ESP" /mnt/microos-efi
  btrfs subvolume get-default /mnt/microos-top
  btrfs subvolume list /mnt/microos-top
  ls -l /mnt/microos-efi/EFI/BOOT
  ls -l /mnt/microos-top/@/root/.ssh /mnt/microos-top/@/var/log
  ls -l /mnt/microos-root/etc/cloud/cloud.cfg.d
  # Si hay journal persistente:
  journalctl --directory=/mnt/microos-top/@/var/log/journal --list-boots
  umount /mnt/microos-{efi,root,top}
  ```

- Si los archivos están intactos y fue una actualización, usa en GRUB una entrada de snapshot conocida si está disponible; tras arrancar, ejecuta `transactional-update rollback` sobre el snapshot bueno y verifica el nuevo boot. Si no puedes arrancar ningún snapshot, recoge logs y respaldo de los subvolúmenes de datos mediante Rescue; restaura un backup conocido o reinstala explícitamente con `--reinstall` **solo** tras asegurar esos datos. En el caso de claves SSH, además de permisos `0700`/`0600`, conserva las etiquetas de la política MicroOS; no repares desactivando SELinux. No ejecutes `btrfs check --repair` ni regeneres GRUB sin diagnóstico y copia.
- La huella SSH de Rescue no es la del sistema instalado. Después de una **reinstalación** usa la nueva línea de `known_hosts` emitida por el instalador, no sustituyas automáticamente un pin ante un aviso inesperado.

## Evidencia y límites

- Verificados localmente el enlace oficial ARM64, firma PGP, suma SHA-256 y estructura del QCOW2, el rechazo a un checksum fijado incorrecto y la expansión de GPT sobre un archivo de disco descartable de 40 GB. En el appliance inspeccionado (`VERSION_ID=20261125`, SHA-256 `a2f5d97e6a5e1a48a7084cf21499a5a7c7757b59b1744cf69fb2165945919af3`) se comprobaron la ESP AArch64, los subvolúmenes y la presencia del datasource Hetzner, NetworkManager, health-checker, Podman y el generador Quadlet. La suma es evidencia de la muestra, no un valor que deba usarse tras cambiar el alias oficial.
- Con el código de cloud-init extraído del appliance y el fixture upstream de Hetzner, se obtuvo un perfil NetworkManager ligado por MAC, con `method=auto` para IPv4, `method=manual` para IPv6 y la puerta de enlace del fixture. Los scripts pasaron `bash -n` y ShellCheck; el preflight rechazó x86_64.
- En el CAX11 real, el snapshot oficial `20261201` pasó instalación, comprobación idempotente desde Rescue y primer arranque UEFI. SSH IPv4 se autenticó con clave y huella fijada; cloud-init acabó sin errores, SELinux está en enforcing, Btrfs quedó en 38,13 GiB con raíz RO, y se verificaron Snapper, disponibilidad de transactional-update, Podman y generación en seco de Quadlet. La salida HTTPS por IPv6 funcionó desde el servidor; SSH externo por IPv6 queda sin probar.
- Health-checker devolvió éxito en el primer arranque, pero registró un error de escritura de `/boot/grub2/grubenv` por estar en solo lectura. Quedan pendientes resolver ese aviso antes de la prueba de rollback automático, un ciclo transaccional con reinicios y datos de prueba, ejecución real de Quadlet y telemetría de los agentes.
- Fuentes: [descarga oficial MicroOS](https://get.opensuse.org/microos/), [verificador y ancla de Kube-Hetzner](https://github.com/mysticaltech/terraform-hcloud-kube-hetzner/tree/17e4746de8c49ffd9b6825643345d7231d48c9c4/packer-template), [IMDS de Hetzner](https://docs.hetzner.cloud/reference/cloud#description/server-metadata), [datasource Hetzner cloud-init 25.1.3](https://github.com/canonical/cloud-init/blob/25.1.3/cloudinit/sources/DataSourceHetzner.py), [fixture dual-stack del datasource](https://github.com/canonical/cloud-init/blob/25.1.3/tests/unittests/sources/test_hetzner.py), [configuración de red cloud-init](https://docs.cloud-init.io/en/latest/reference/base_config_reference.html), [Primary IPs](https://docs.hetzner.com/cloud/servers/primary-ips/primary-ip-configuration/), [transactional-update](https://github.com/openSUSE/transactional-update), [Quadlet](https://docs.podman.io/en/latest/markdown/podman-systemd.unit.5.html).
