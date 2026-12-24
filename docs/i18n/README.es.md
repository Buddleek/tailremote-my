<div align="center">

<br />

<img src="../assets/logo.png" width="88" height="88" alt="TailRemote" />

# TailRemote

**El escritorio remoto más rápido. Host nativo de 0,5 MB (macOS · Windows · Linux) por NetBird y LAN.**

**[Apps nativas: iPad, Android, Escritorio y Steam Deck (vía Steam) · Unirse a TestFlight →](https://tailremote.com/es/apps)**

**[Sitio web](https://tailremote.com/es)** &nbsp;·&nbsp; **[Docs](https://tailremote.com/es/docs)** &nbsp;·&nbsp; **[N.º 1 Benchmark](https://tailremote.com/blog/fastest-remote-desktop-benchmark)** &nbsp;·&nbsp; **[Benchmark Mac](https://tailremote.com/blog/best-remote-desktop-for-mac-benchmark)** &nbsp;·&nbsp; **[Apoyar](https://buymeacoffee.com/lewisorton)**

> **Nota sobre el fork:** Este repositorio es un fork de [LewisOrton/tailremote](https://github.com/LewisOrton/tailremote). El canal HTTPS de Tailscale Serve se ha sustituido por una **malla NetBird de IPv4 directa (HTTP)**: el host sirve HTTP simple en su propia dirección NetBird (`http://<netbird-ip>:7443`) y autentica a los pares por su IP de origen. No se necesita Tailscale, MagicDNS ni certificados HTTPS. Las compilaciones y la comprobación de actualizaciones apuntan a las [Releases](https://github.com/Buddleek/tailremote-my/releases) de este fork.

<sub>
<a href="../../README.md">English</a> ·
<a href="README.zh-CN.md">简体中文</a> ·
<a href="README.zh-TW.md">繁體中文</a> ·
<a href="README.ja.md">日本語</a> ·
<a href="README.ko.md">한국어</a> ·
<a href="README.de.md">Deutsch</a> ·
<a href="README.fr.md">Français</a> ·
<b>Español</b> ·
<a href="README.pt.md">Português</a>
</sub>

<br /><br />

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../assets/hero-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="../assets/hero-light.svg" />
  <img src="../assets/hero-dark.svg" width="900" alt="TailRemote: host nativo de menos de 0,5 MB para macOS, Windows y Linux (Wayland) transmitiendo HEVC por hardware a 120fps por WebRTC P2P a cualquier navegador" />
</picture>

</div>

<br />

> Todos los navegadores modernos ya decodifican HEVC por hardware sobre WebRTC. Tus dispositivos ya comparten un túnel cifrado de WireGuard. Sin embargo, el software de escritorio remoto sigue pidiendo clientes Electron de 100 MB, cuentas en la nube y servidores de retransmisión de terceros.
>
> **TailRemote es el host nativo de 0,5 MB que faltaba.** Instálalo en macOS, Windows o Linux (Wayland), abre un enlace o escanea un código QR en cualquier ordenador, iPad o móvil, y tendrás tu pantalla al instante - hasta 120fps, punto a punto.

<br />

## Inicio rápido

Pídele a tu agente que lo instale:

```text
Lee https://raw.githubusercontent.com/Buddleek/tailremote-my/main/SKILL.md e instala TailRemote en este equipo.
```

O, si prefieres el método tradicional:

| Plataforma | Requisitos | Descarga directa |
| :--- | :--- | :--- |
| **macOS** | macOS 13.0+ (Apple Silicon) | [TailRemote-arm64.dmg](https://github.com/Buddleek/tailremote-my/releases/latest/download/TailRemote-arm64.dmg) |
| **Windows** | Windows 10 / 11 (x64) | [TailRemote-windows-x64-setup.exe](https://github.com/Buddleek/tailremote-my/releases/latest/download/TailRemote-windows-x64-setup.exe) · [Portable .zip](https://github.com/Buddleek/tailremote-my/releases/latest/download/TailRemote-windows-x64.zip) |
| **Linux** | Wayland · Arch (x86_64) · Ubuntu / Debian (amd64 / arm64) | [Arch `.pkg.tar.zst` & Ubuntu/Debian `.deb`](https://github.com/Buddleek/tailremote-my/releases/latest) · [Matriz de soporte](../../linux/README.md) |

1. **Instala el host** en el equipo que quieres controlar - en macOS, arrastra **TailRemote.app** a `/Applications` y concede permisos de **Grabación de pantalla** y **Accesibilidad**; en Windows, ejecuta el instalador de archivo único (ver [windows/README.md](../../windows/README.md)); en Linux (Wayland), instala el paquete `.pkg.tar.zst` o `.deb` y activa `tailremote-host.service` (consulta [linux/README.md](../../linux/README.md) para ver la matriz de soporte completa).
2. **Únete a una red NetBird** - instala [NetBird](https://netbird.io) en el host y en el dispositivo desde el que te conectarás, inicia sesión en ambos en la misma red NetBird (o usa el modo **LAN / VPN** para redes locales, Headscale, ZeroTier o WireGuard propio). No hacen falta Tailscale, configuración `serve` ni certificados HTTPS: el host escucha con HTTP simple en su dirección IPv4 de NetBird, puerto `7443`.
3. **Conéctate** abriendo `http://<netbird-ip>:7443` en cualquier navegador o escaneando el código QR en TailRemote - sin instalar visor de TailRemote (el dispositivo visor debe estar en la misma red NetBird o llegar al host por LAN / VPN).

> **Notas de ACL y firewall:** la interfaz web usa `tcp:7443` en la IP NetBird del host, mientras que el flujo WebRTC usa UDP efímero punto a punto (`udp:*`). Permite ambos del visor al host en las políticas de acceso de NetBird y en los firewalls del sistema para que ICE no se quede en `checking`. En Windows, el instalador añade una regla de entrada `TailRemote (NetBird)` para TCP 7443. El descubrimiento de pares y las peticiones entre dispositivos se limitan a la IP NetBird del host y a los pares NetBird conocidos.
>
> Como el canal NetBird es HTTP simple dentro del túnel WireGuard de NetBird, los navegadores pueden tratar `http://<netbird-ip>:7443` como un origen no seguro. Si el portapapeles o el bloqueo del puntero se bloquean, añade el origen a `chrome://flags/#unsafely-treat-insecure-origin-as-secure` (o la opción equivalente de tu navegador).

<br />

## Comparativa

<div align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../assets/compare-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="../assets/compare-light.svg" />
  <img src="../assets/compare-dark.svg" width="800" alt="Comparación de funciones de TailRemote con TeamViewer, RustDesk, Parsec y Moonlight + Sunshine" />
</picture>
</div>

<details>
<summary>Ver la tabla comparativa completa</summary>

| | **TailRemote** | TeamViewer | RustDesk | Parsec | Moonlight + Sunshine |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **Visor web (sin aplicación)** | **Cualquier navegador** | De pago / cuenta | Pro / vista previa | Chromium (hosts Windows) | No |
| **Tamaño del host** | **~0.5 MB** (macOS / Win / Linux) | 65–200 MB | 26–89 MB | 50–120 MB instalado (descargador de 3–5 MB) | 10–43 MB (Sunshine) |
| **Sin cuenta / sin barrera de pago** | **Sí** (AGPL-3.0, P2P) | De pago / ventanas emergentes | **Sí** (Alojamiento propio) | Cuenta / Warp de pago | **Sí** |
| **HEVC por hardware a 120fps** | **Sí** | No (60fps máx.) | **Sí** | **Sí** | **Sí** |
| **Pantalla virtual + ajuste** | **Sí** (macOS / Win / Linux) | De pago / limitado | Solo Windows | Windows (extras de pago) | VDD externo |
| **Desbloqueo remoto (bloqueo / UAC)** | **Sí** | **Sí** | **Sí** | **Sí** | **Sí** |
| **Compatible con agentes** | **Sí** (CLI + `SKILL.md`) | No | No | No | No |
| **Host Linux** | **Sí** (Wayland · [matriz](../../linux/README.md)) | **Sí** | **Sí** | Solo cliente | **Sí** |
| **Streaming HDR10** | **Sí** (Windows) | No | No | No | **Sí** |
| **Soporte puntual (sin VPN)** | No | **Sí** | **Sí** | Cuenta | No |
| **Croma 4:4:4** | No (4:2:0) | No | **Sí** | De pago (Warp) | **Sí** |
| **Mando** | No | No | No | **Sí** | **Sí** |

</details>

<br />

## Bajo el capó

<div align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../assets/arch-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="../assets/arch-light.svg" />
  <img src="../assets/arch-dark.svg" width="900" alt="Arquitectura P2P sin servidores intermedios de TailRemote: cualquier navegador se conecta directamente al host macOS, Windows o Linux por WebRTC DTLS/SRTP sobre NetBird WireGuard o LAN" />
</picture>
<br /><br />
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../assets/stack-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="../assets/stack-light.svg" />
  <img src="../assets/stack-dark.svg" width="900" alt="Arquitectura nativa sin frameworks de TailRemote: captura con ScreenCaptureKit, DXGI y Wayland/PipeWire; HEVC por hardware con VideoToolbox, NVENC/AMF/QSV y VA-API; y TailRTC propio sin Electron ni Qt" />
</picture>
</div>

<br />

- **Motor WebRTC propio en C puro (`TailRTC`)** - Sustituye el pesado `libwebrtc` de Google por una pila C11 compacta ([`tailrtc/`](../../tailrtc/README.md)) con vídeo HEVC/H.264 por hardware (`VideoToolbox`, NVENC, AMF, QuickSync, VA-API), audio Opus (`AudioToolbox` de Apple en macOS, `TailOpus` integrado en Windows y Linux), control de congestión y canales de datos. Reduce el `.dmg` firmado de macOS a **`0,57 MB`**.
- **Hosts nativos sin frameworks** - Escritos directamente sobre APIs del sistema: AppKit puro y `Network.framework` en macOS, Win32/Direct2D puro y Winsock2 en Windows (`0,53 MB`), y en Linux interfaz Hub nativa en Wayland en C11 puro, audio PipeWire, captura y entrada Wayland/portal, portapapeles, activación automática de pantalla con bloqueo de suspensión y Wake-on-LAN ([linux/README.md](../../linux/README.md)). Sin WebView, FFmpeg ni DLLs externas.
- **Diseñado para escritorio y táctil** - Abre ventanas independientes sin bordes en macOS y Windows, o la interfaz Hub nativa de Wayland en Linux; en móviles y tablets ofrece cursor local fluido, controles táctiles flotantes con arrastre con una mano, modificadores según SO (`⌘ ⌃ ⌥ ⇧` / `Ctrl Win Alt`), modos de transmisión **`Maxxing`** / **`Ahorro de datos`** y transferencia de archivos en 3 zonas (**Descargas**, **Escritorio**, **Portapapeles**).
- **Pantallas virtuales y desbloqueo remoto** - Pantallas virtuales Retina HiDPI nativas en Mac headless, controlador VDD open source en 1 clic con verificación SHA-256 en Windows, pantallas virtuales nativas en Linux (Hyprland, Sway, GNOME y KDE Plasma 6) y un diminuto servicio local `SMAppService` LaunchDaemon / Windows Service para pantalla de bloqueo y UAC.

<br />

## CLI y agentes de IA

macOS, Windows y Linux incluyen una CLI `tailremote` con salida en texto plano para personas y agentes de IA (ver [SKILL.md](../../SKILL.md)):

```sh
tailremote start                                           # Inicia el host en segundo plano y muestra la URL (Linux: tailremote up)
tailremote status                                          # URL, pantallas, permisos, sesiones y nodos en línea
tailremote wake <peer|mac>                                 # Despierta un equipo en suspensión por LAN o relay NetBird (macOS / Windows)
tailremote display add --width 1920 --height 1080 --hidpi  # Crea una pantalla virtual 2x HiDPI (macOS)
tailremote stop                                            # Detiene el host (Linux: systemctl --user stop tailremote-host.service)
```

<details>
<summary><b>Compilar desde el código fuente y desarrollo</b></summary>

<br />

```sh
# macOS (Swift 5.10+ / Xcode Command Line Tools)
./macos/install.sh
open ~/Applications/TailRemote.app

# Windows (CMake 3.24+ / Visual Studio 2022 Build Tools)
.\windows\build.ps1 -Architecture x64

# Linux (CMake + Ninja + Wayland + PipeWire + OpenSSL)
cmake -S linux -B linux/build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build linux/build
```

Consulta **[docs/DEVELOPMENT.md](../DEVELOPMENT.md)** para notarización de Apple (`macos/release.sh`), benchmarks y pruebas E2E.

</details>

<br />

## Filosofía

TailRemote es un proyecto **open-source con criterio propio** (no abierto a contribuciones externas) mantenido bajo un enfoque clean-room, por lo que no se necesitan ni se aceptan Pull Requests externos ni parches o propuestas de implementación de código (los PR externos se cierran automáticamente). Lo que realmente ayuda es abrir un [Issue](https://github.com/Buddleek/tailremote-my/issues) con informes de errores claros y pasos para reproducirlos, casos de prueba, diagnósticos reales (incluido `tailremote status`) o sugerencias de funciones y diseño.

<br />

## Apoyar

Si TailRemote reemplazó una suscripción de escritorio remoto de pago o te ahorró problemas, puedes apoyar su desarrollo:

[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-Support%20TailRemote-FFDD00?style=for-the-badge&logo=buy-me-a-coffee&logoColor=000000)](https://buymeacoffee.com/lewisorton)

---

<div align="center">

<sub>
Licenciado bajo <a href="../../LICENSE">AGPL-3.0</a> · <a href="../../SECURITY.md">Seguridad</a> · <a href="../../THIRD_PARTY_LICENSES.md">Licencias de terceros</a> · No afiliado a Tailscale Inc. ni a NetBird GmbH.<br />
Creado por <a href="https://lewiso.com/about">Lewis Orton</a> · <a href="https://buymeacoffee.com/lewisorton">Apoyar</a> · Fork NetBird mantenido por <a href="https://github.com/Buddleek">Buddleek</a>
</sub>

</div>
