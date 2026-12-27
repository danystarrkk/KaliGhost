<div align="center">

<img src="./assets/bannerkalighost.jpeg" alt="KaliGhost Banner" width="100%" />

# KaliGhost

**Entorno de pentesting sobre Docker con soporte dual para Kali Linux (`kalighost`) y Arch Linux + BlackArch (`ghostrider`), red L2 `macvlan` sobre Wi-Fi (`nftables`), DHCP dinámico del router, VPN aislada, passthrough interactivo de hardware y terminal gráfica Kitty.**

![Linux](https://img.shields.io/badge/OS-Linux-1F2937?style=flat-square&logo=linux&logoColor=white)
![Docker](https://img.shields.io/badge/Docker-macvlan-2496ED?style=flat-square&logo=docker&logoColor=white)
![Distros](https://img.shields.io/badge/Distros-Fedora%20%7C%20Debian%20%7C%20Arch-5FA8D3?style=flat-square)
![Shells](https://img.shields.io/badge/Shells-Bash%20%7C%20Zsh%20%7C%20Fish%20%7C%20POSIX-73C991?style=flat-square)
![nftables](https://img.shields.io/badge/nftables-%3E%3D%201.0-4B5563?style=flat-square)
[![License: MIT](https://img.shields.io/badge/License-MIT-D97706?style=flat-square)](./LICENSE)

</div>

---

## Características principales

- **Soporte multi-distro automático:** detecta la familia desde `/etc/os-release` (`ID` / `ID_LIKE`, con fallback por gestor) para **Fedora/RHEL** (`dnf`, con `xhost`), **Debian/Ubuntu/Mint/Pop!_OS/Kali** (`apt-get`) y **Arch/Manjaro/EndeavourOS/CachyOS/Garuda** (`pacman`).
- **Soporte dual de contenedores (`kalighost` y `ghostrider`):** bajo el mismo CLI `kalighost` puedes instalar **Kali Linux** (`kalighost`), **Arch Linux + BlackArch** (`ghostrider`, con helper AUR a elección: `yay`, `paru` o `none`), o **ambos en paralelo** compartiendo la red `kalighost-macvlan` y `table netdev wifi_bridge`. Si solo existe uno, los comandos lo eligen automáticamente; si coexisten ambos, muestran un selector interactivo (o aceptan `--target` / `--all` / argumento posicional).
- **Imágenes base listas para GUI acelerada:** `Dockerfile` (`kali-rolling`) y `Dockerfile.arch` (`archlinux:base-devel` con Pacman `DisableSandbox`, `[multilib]`, repositorios BlackArch sincronizados, `wheel` + `sudo`, `en_US.UTF-8`, `man-pages`, `pipx`/`venv` para PEP 668, y `--ulimit nofile=1024:524288` para `fakeroot`/`makepkg`). Ambas incluyen runtime OpenGL/Mesa para Kitty, `dbus-run-session`, acceso GPU por GID (`/dev/dri`) y manejo condicional de SELinux.
- **Red L2 real sobre Wi-Fi (`macvlan` + `nftables`):** supera la limitación 802.11 de 3 direcciones mediante MAC-NAT de Capa 2 en `table netdev wifi_bridge`, obtiene IPv4 dinámica por DHCP del router (`--ipam-driver=null`), soporta múltiples contenedores simultáneos con roaming automático (`kalighost-dhcp-watch` + dispatcher `99-zz-kalighost-wifi-bridge`) y convive con puentes Wi-Fi existentes en el host (por ejemplo, setups QEMU/KVM con `99-qemu-wifi-bridge`) sin modificarlos.
- **Passthrough interactivo, fail-closed y consciente de contenedores hermanos (`pentest-usb` / `kalighost usb`):** mueve adaptadores Wi-Fi USB secundarios (`phyX`) al network namespace del contenedor seleccionado (`iw phy set netns` / devolución con `nsenter`) y expone en caliente seriales Arduino/ESP32 (`/dev/ttyUSB*`, `/dev/ttyACM*`, con soporte para grupos `dialout` y `uucp` en Arch) y Bluetooth/USB (`/dev/bus/usb/*/*`), excluyendo la interfaz padre Wi-Fi, cualquier disco del host y dispositivos ya asignados al contenedor hermano.
- **Runtime persistente desacoplado del repositorio:** instala el CLI en `~/.local/bin/kalighost`, los scripts y ambos Dockerfiles en `~/.local/share/kalighost/`, la configuración global de red en `~/.config/kalighost/env` y cada perfil en `~/.config/kalighost/profiles/<perfil>.env` (`0700`/`0600`), integrando `bash`, `zsh`, `fish`, `dash` y `ksh` sin contaminar variables de entorno del shell.
- **Salida minimalista por defecto:** `pentest` muestra únicamente `[+] Desplegando terminal...` y `[+] Terminal lista.` (con errores siempre visibles en `stderr` y flag `-v`/`--verbose` para diagnóstico completo).

---

## Requisitos previos

- **Linux** con sesión gráfica X11 o Wayland/XWayland y `systemd` / Docker Engine activo.
- **`nftables >= 1.0`** (requerido para operar `macvlan` sobre Wi-Fi).
- `kalighost.sh setup` verifica las dependencias y sugiere o instala únicamente lo que falte (sin sobrescribir una instalación funcional de Docker).

| Familia | Distribuciones | Paquetes base y opcionales (GUI / Wi-Fi / USB) |
| --- | --- | --- |
| **Fedora** (`dnf`) | Fedora, RHEL, CentOS, Rocky, AlmaLinux | `moby-engine docker-cli`, `nftables`, `iproute`, `xhost`, `iw`, `usbutils`, `NetworkManager` |
| **Debian** (`apt-get`) | Debian, Ubuntu, Linux Mint, Pop!_OS, Kali, Raspbian | `docker.io` *(o Docker CE)*, `nftables`, `iproute2`, `x11-xserver-utils`, `iw`, `usbutils`, `network-manager` |
| **Arch** (`pacman`) | Arch Linux, Manjaro, EndeavourOS, CachyOS, Garuda, ArcoLinux | `docker`, `nftables`, `iproute2`, `xorg-xhost`, `iw`, `usbutils`, `networkmanager` |

---

## Instalación rápida

```bash
git clone https://github.com/danystarrkk/KaliGhost
cd KaliGhost
chmod +x kalighost.sh

# Opcional: previsualizar diagnóstico y plan para Kali o Arch sin aplicar cambios
./kalighost.sh setup --dry-run
./kalighost.sh setup --target ghostrider --aur-helper yay --dry-run

# Instalación interactiva (preflight, interfaz padre, distro Kali/Arch, AUR, build, password vía chpasswd e integración de shell)
./kalighost.sh setup
```

Durante `setup`, KaliGhost:
1. Instala `~/.local/bin/kalighost` y sincroniza los helpers, `Dockerfile` y `Dockerfile.arch` en `~/.local/share/kalighost/`.
2. Permite elegir la distribución base: **Kali Linux** (`kalighost`) o **Arch Linux + BlackArch** (`ghostrider`, eligiendo `yay`, `paru` o `none` para AUR). Puedes ejecutar `kalighost setup` de nuevo en cualquier momento para añadir el segundo contenedor.
3. Guarda la red compartida en `~/.config/kalighost/env` y cada perfil en `~/.config/kalighost/profiles/<perfil>.env` (la contraseña se aplica directo con `chpasswd` y **nunca** se persiste).
4. Permite integrar `pentest`, `pentest-usb`, `pentest-renew`, `pentest-status` y `pentest-stop` en `zsh`, `bash`, `fish`, `dash` o `ksh`.

---

## Uso diario y coexistencia (`kalighost` + `ghostrider`)

Una vez instalado `~/.local/bin/kalighost` (y recargada tu shell), los comandos se adaptan dinámicamente:
- **1 contenedor instalado:** se selecciona automáticamente sin preguntar.
- **2 contenedores instalados:** muestra un menú interactivo (o puedes pasar el objetivo directo: `pentest ghostrider`, `pentest kali`, `--target arch`, `--all`).

| Comando | Descripción |
| --- | --- |
| `pentest [objetivo]` / `kalighost start` | Arranca el contenedor, asegura `wifi_bridge`, obtiene/preserva DHCP y abre Kitty con título propio (`kalighost` o `ghostrider`). |
| `pentest -v` / `pentest --verbose` | Igual que `pentest`, mostrando todos los logs de diagnóstico (`wlo1`, `wifi_bridge`, `dhcpcd`, IP, MAC, `DISPLAY`). |
| `pentest --renew-dhcp` | Fuerza la renovación del lease DHCP al abrir una nueva ventana de Kitty. |
| `pentest-usb` / `kalighost usb` | Selector interactivo para pasar o devolver Wi-Fi USB (`phyX`), seriales Arduino/ESP32 y Bluetooth/USB, bloqueando doble-attach entre contenedores hermanos. |
| `kalighost usb --list` / `--detach` | Lista dispositivos detectados/protegidos y adjuntos en ambos contenedores, o devuelve dispositivos al host. |
| `kalighost restart [objetivo\|--all]` | Detiene y reinicia el contenedor seleccionado (o ambos con `--all`). |
| `pentest-stop [objetivo\|--all]` / `kalighost stop` | Detiene el watcher DHCP y el contenedor, removiendo únicamente su MAC de `wifi_bridge` y preservando `xhost` si el contenedor hermano sigue activo. |
| `pentest-renew [objetivo\|--all]` / `kalighost renew` | Renueva el lease DHCP en `eth0` sin abrir otra ventana de Kitty (soporta `--dry-run`). |
| `kalighost status [objetivo]` | Panel de diagnóstico unificado: host, todos los contenedores instalados (distro, IP, MAC, VPN `tun0`, watcher), `nftables` y dispatchers. |
| `kalighost prune-macs` | Poda MACs huérfanas de `table netdev wifi_bridge` verificando contenedores Docker y VMs QEMU activas. |
| `kalighost uninstall [objetivo\|--all]` | Desinstalación selectiva (conserva la red `kalighost-macvlan` y configuración global si el otro contenedor sigue instalado) o completa. |
| `-t/--target` / `--all` / `--aur-helper` / `--dry-run` / `-y` / `--no-color` | Flags globales de selección de perfil, modo preview y automatización. |

---

## Perfil Arch Linux + BlackArch (`ghostrider`)

`Dockerfile.arch` parte de `docker.io/library/archlinux:base-devel` e incluye una base estable pensada para pentesting en contenedores:
- **Sistema endurecido para Docker:** Pacman 7.0+ con `DisableSandbox`, repositorio `[multilib]`, `NoExtract` removido para conservar páginas `man` y locales (`en_US.UTF-8`), `!debug` en `/etc/makepkg.conf`, grupo `wheel` con `sudo` protegido por contraseña (la regla temporal de build AUR se borra dentro de la misma capa `RUN`) y `--ulimit nofile=1024:524288` para evitar bloqueos de `fakeroot`.
- **Stack base incluido:** herramientas de red/recon (`iproute2`, `dhcpcd`, `openvpn`, `bind`, `openbsd-netcat`, `nmap`, `tcpdump`, `socat`, `whois`, `traceroute`, `proxychains-ng`, `ethtool`, `net-tools`), utilidades de passthrough (`usbutils`, `pciutils`, `iw`, `wireless_tools`, `rfkill`), entorno interactivo (`zsh`, `bash`, `kitty`, `tmux`, `nano`, `neovim`, `man-db`, `man-pages`, `ripgrep`, `fd`, `jq`, `7zip`, `openssh`, `gnupg`, `dbus`, `mesa`) y Python compatible con PEP 668 (`python`, `python-pip`, `python-pipx`, `python-virtualenv`).
- **BlackArch listo bajo demanda:** los repositorios y llaves de BlackArch quedan sincronizados sin inflar la imagen con los 60–120 GB del grupo completo:
  ```bash
  # Listar categorías disponibles en BlackArch
  pacman -Sg | grep blackarch

  # Instalar herramientas individuales o una categoría concreta
  sudo pacman -S gobuster ffuf sqlmap
  sudo pacman -S blackarch-recon
  ```
- **Python (PEP 668) y AUR:** usa `pipx install <cli>` o `python -m venv` para herramientas Python, y `yay -S <paquete>` / `paru -S <paquete>` según el helper elegido durante `setup`.

---

## Arquitectura

```mermaid
flowchart LR
    subgraph Host["Host Linux (Fedora / Debian / Arch)"]
        CLI["kalighost (~/.local/bin/kalighost)"]
        NIC["Interfaz padre (wlo1 / eth0)"]
        NFT["nftables: table netdev wifi_bridge (L2 MAC-NAT)"]
        NM["NM Dispatcher: 99-zz-kalighost-wifi-bridge"]
        HW["Hardware secundario: Wi-Fi USB (phyX), ttyUSB/ttyACM, USB/BT"]
        X11["X11 / XWayland (/tmp/.X11-unix)"]
    end

    subgraph Docker["Docker (kalighost-macvlan · --ipam-driver=null)"]
        CONT1["kalighost (Kali · no-root, NET_ADMIN/NET_RAW)"]
        CONT2["ghostrider (Arch + BlackArch + AUR · no-root)"]
        ETH["eth0 por contenedor (DHCP del router + dhcp-watch)"]
        VPN["tun0 por contenedor (OpenVPN / WireGuard aislada)"]
        KITTY["Kitty (OpenGL/Mesa · --title por contenedor)"]
    end

    CLI --> CONT1
    CLI --> CONT2
    NIC <--> NFT
    NM -. roaming .-> NFT
    NFT <--> ETH
    CONT1 --- ETH
    CONT2 --- ETH
    CONT1 --- VPN
    CONT2 --- VPN
    CONT1 --- KITTY
    CONT2 --- KITTY
    KITTY -. X11 .-> X11
    HW -- "iw phy set netns / mknod + chown (exclusivo por contenedor)" --> CONT1
    HW -. "exclusivo" .-> CONT2
```

### Componentes del repositorio

| Archivo | Rol |
| --- | --- |
| [`kalighost.sh`](./kalighost.sh) | Orquestador principal CLI/TUI: preflight multi-distro, perfiles `kalighost`/`ghostrider`, resolución dinámica, instalación en `~/.local` y diagnóstico. |
| [`Dockerfile`](./Dockerfile) | Imagen base `kali-rolling` con herramientas de red, `dhcpcd-base`, `openvpn`, Kitty y librerías OpenGL/GLX/EGL. |
| [`Dockerfile.arch`](./Dockerfile.arch) | Imagen base `archlinux:base-devel` con Pacman endurecido para Docker, repositorios BlackArch sincronizados, stack base pentest y `yay-bin`/`paru-bin` opcional. |
| [`scripts/init.sh`](./scripts/init.sh) | Build por distro (`-f`), detección de cambio de distro/AUR por labels OCI, `kalighost-macvlan` multi-contenedor, SELinux condicional, GPU por GID y `--ulimit nofile`. |
| [`scripts/pentest.sh`](./scripts/pentest.sh) | Wrappers de sesión Bash/Zsh delegando al CLI `kalighost` (sin exportar variables globales), watcher DHCP, guarda de `xhost` multi-contenedor y arranque de Kitty vía `dbus-run-session`. |
| [`scripts/pentest-posix.sh`](./scripts/pentest-posix.sh) | Aliases POSIX (`sh`/`dash`/`ksh`) apuntando a `~/.local/bin/kalighost`. |
| [`scripts/wifi-bridge.sh`](./scripts/wifi-bridge.sh) | Gestión idempotente multi-contenedor de `table netdev wifi_bridge`, poda de MACs huérfanas y dispatcher `99-zz-kalighost-wifi-bridge`. |
| [`scripts/usb-passthrough.sh`](./scripts/usb-passthrough.sh) | Detección fail-closed, bloqueo de doble-attach entre contenedores hermanos y selector interactivo para Wi-Fi USB (`phyX`), seriales (`dialout`/`uucp`) y Bluetooth/USB. |

---

## Seguridad y límites

### Qué hace
- **Sin `--privileged` ni `--network host`:** el contenedor corre con usuario no-root, solo las capabilities `NET_ADMIN` y `NET_RAW`, `/dev/net/tun` y las reglas `--device-cgroup-rule` mínimas (`c 188:* rmw` para `ttyUSB`, `c 166:* rmw` para `ttyACM`, `c 189:* rmw` para `/dev/bus/usb`).
- **Aislamiento de VPN:** cualquier túnel (`tun0`) vive dentro del network namespace del contenedor y no modifica las rutas ni el DNS del host.
- **Passthrough fail-closed con confirmación `[PLAN]`:** `usb-passthrough.sh` excluye estrictamente la interfaz padre Wi-Fi (`wlo*`/`phy0`), todas las rutas default IPv4/IPv6, padres `macvlan`, dispositivos USB que respalden el uplink del host y cualquier dispositivo de almacenamiento/bloques (`bInterfaceClass 08` / nodos `block`), revalidando justo antes de ejecutar `iw` o `mknod`.
- **Sin secretos persistidos:** ni `Dockerfile` ni `~/.config/kalighost/env` almacenan contraseñas.
- **SELinux respetado:** `--security-opt label=disable` se aplica únicamente si SELinux está activo, sin reetiquetar `/tmp/.X11-unix` con `:z`/`:Z`.
- **Convivencia con puentes Wi-Fi existentes en el host:** `99-zz-kalighost-wifi-bridge` corre después de `/etc/NetworkManager/dispatcher.d/99-qemu-wifi-bridge` cuando existe en el host y **nunca lo modifica ni destruye la tabla compartida `wifi_bridge`** si otros puentes o invitados activos la comparten.

### Qué no hace (limitaciones conocidas)
- **Tráfico directo Host ↔ Contenedor:** por diseño del driver `macvlan` en el kernel Linux, el contenedor alcanza el router, la LAN, Internet y otros invitados, pero no la IP física de la misma interfaz padre del host.
- **Aislamiento gráfico X11 estricto:** compartir `/tmp/.X11-unix` con `xhost` permite ejecutar Kitty y apps X11/OpenGL nativamente, pero comparte el servidor X11 de la sesión gráfica del usuario.
- **Cambio de adaptador físico padre (`wlo1` ↔ `eth0`):** el roaming entre redes Wi-Fi sobre la misma interfaz es automático; si cambias de interfaz física padre, ejecuta `kalighost setup` o `./scripts/init.sh --recreate-network`.

---

## Troubleshooting rápido

- **`pentest` no abre la ventana de Kitty:** ejecuta `pentest --verbose` y verifica `DISPLAY` y los permisos de `xhost` en la sesión gráfica actual.
- **Cambio de interfaz física padre (`wlo1` ↔ `eth0`):** el roaming entre redes Wi-Fi sobre la misma interfaz es automático; si cambias de adaptador físico padre, ejecuta `kalighost setup` o `./scripts/init.sh --recreate-network` (reconecta automáticamente todos los contenedores en `kalighost-macvlan`).
- **No hay ping directo del host a la IP del contenedor:** es el comportamiento esperado del driver `macvlan` en el kernel Linux (el contenedor sí alcanza router, LAN, Internet y otros invitados).
- **Error `libalpm.so.XX: cannot open shared object file` en `yay`/`paru` tras un `pacman -Syu` mayor (Arch):** `pacman` sigue funcionando normalmente; reconstruye el helper en ~15 segundos dentro de `ghostrider`:
  ```bash
  sudo pacman -Syu
  git clone --depth 1 https://aur.archlinux.org/yay-bin.git /tmp/aur-rebuild && (cd /tmp/aur-rebuild && makepkg -si) && rm -rf /tmp/aur-rebuild
  ```
  *(Sustituye `yay-bin` por `paru-bin` si elegiste `paru`.)*

---

## Desinstalación

```bash
# Previsualizar qué recursos se eliminarán (o solo uno de los perfiles)
kalighost uninstall --dry-run
kalighost uninstall ghostrider --dry-run

# Desinstalación interactiva (selectiva si coexisten kalighost y ghostrider, o completa con --all)
kalighost uninstall
```

Si eliminas solo un perfil mientras el otro sigue instalado, `kalighost uninstall` conserva intactos `kalighost-macvlan`, `~/.config/kalighost/env`, el CLI local y la tabla compartida `wifi_bridge`. Al eliminar el último contenedor (o usar `--all`), verifica que no queden otros contenedores adjuntos antes de eliminar la red `macvlan` y ofrece limpiar la configuración global y residuos heredados.

Para eliminar también el binario y los helpers locales:

```bash
rm -rf ~/.local/bin/kalighost ~/.local/share/kalighost
```

---

## Aviso legal y uso ético

Este proyecto está diseñado exclusivamente para **laboratorios controlados, educación en ciberseguridad y auditorías autorizadas**. El usuario es el único responsable de contar con autorización explícita antes de realizar pruebas de seguridad sobre cualquier red, sistema o dispositivo.

---

## Licencia

Este proyecto se distribuye bajo la licencia **MIT**. Consulta el archivo [`LICENSE`](./LICENSE) para más detalles.
