# MCP Gateway para el SOC — todo en `/opt`

Instalador único (`install_mcp_gateway_v2.sh`) que deja en una VM Ubuntu los MCP
del SOC detrás de un **Docker MCP Gateway**. El cliente (Kiro, opencode, Claude)
usa un solo endpoint y un solo token. Las versiones están fijadas en
`versions.lock`: imágenes Docker por digest, paquetes npm y Python por versión,
repositorios por commit.

## Arquitectura

```
Cliente AI (otro PC)
        │  HTTP <ip-gateway>:8811/mcp  +  Authorization: Bearer <gateway token>
        ▼
Docker MCP Gateway  (systemd, perfil "mcp-gateway")
        │  remote (streamable-http, SOLO 127.0.0.1)
        ├─ 3001  remnux-mcp-server        (systemd)
        ├─ 8000  pyghidra-mcp             (contenedor)
        ├─ 8765  r2-mcp                   (contenedor)
        ├─ 8300  x64dbg + supergateway    (systemd)
        ├─ 8400  falcon-mcp               (systemd, read-only)
        ├─ 8500  Cisco Secure Access      (systemd, CiscoDevNet)
        ├─ 8600  Palo-MCP + supergateway  (systemd)
        ├─ 8800  darknet + supergateway   (systemd)
        ├─ 9000  Robin + supergateway     (systemd, contenedor en modo mcp)
        ├─ 9100  Cisco Secure Email       (systemd)
        ├─ GTI                            (alojado por Google, cabecera x-apikey)
        └─ docs.remnux.org                (remoto)
```

El gateway inyecta el token de cada backend. Ningún backend escucha fuera de
loopback.

**Qué no hace este instalador:**

* No toca la red del host: no cambia interfaces, IP, DHCP, rutas, Netplan ni NetworkManager.
* No instala firewall del host (ni ufw ni fail2ban).
* Conserva el entorno gráfico.
* No instala HexStrike.
* No usa nginx ni TLS: el gateway habla HTTP con token Bearer.

> Sin TLS, el gateway solo debe quedar en una red aislada (host-only). Si el
> cliente cruza una red no confiable, usa túnel SSH:
> `ssh -N -L 8811:127.0.0.1:8811 <usuario>@<ip-vm>`.

## Interfaz del gateway

Sin `GATEWAY_BIND`, el instalador busca la única IPv4 que **no** está en la
interfaz de la ruta por defecto (la red host-only). Si encuentra cero o varias,
aborta y pide el valor:

```bash
sudo GATEWAY_BIND=<ip-host-only> bash install_mcp_gateway_v2.sh -y all
```

`GATEWAY_BIND=0.0.0.0` escucha en todas las interfaces. Úsalo solo en una red
de laboratorio aislada.

## Layout (todo bajo `/opt`)

| Ruta | Contenido |
|---|---|
| `/opt/mcp-installer` | instalador base descargado y su versión parcheada |
| `/opt/mcp/node` | Node.js fijado + npm global |
| `/opt/mcp/venvs/{x64dbg,angr,falcon,cisco,cisco-email}` | virtualenvs de backends Python |
| `/opt/mcp/cisco-secure-access` | checkout de Cisco Secure Access (commit fijado) |
| `/opt/mcp/cisco-email-mcp` | checkout de Cisco Secure Email (commit fijado) |
| `/opt/mcp/secrets` | tokens `*.token` (0600) |
| `/opt/mcp/env` | env de servicios y `*.credentials` (0600) |
| `/opt/mcp/config` | `profile.id` y marcas `*.ready` de cada backend |
| `/opt/mcp/docker-mcp-gateway/home` | HOME del gateway (perfil y DB del CLI) |
| `/opt/mcp/docker-mcp-gateway/home/.docker/mcp/catalogs/mcp-gateway` | un YAML `type: remote` por MCP (0600) |
| `/opt/mcp/bin` | `mcp-status.sh`, `mcp-token.sh`, `mcp-client-config.sh` |

## Instalación

### 0. Requisitos

| Elemento | Valor |
|---|---|
| SO | Ubuntu 24.04 LTS, x86_64 |
| Acceso | usuario con `sudo` (se detecta solo; se fuerza con `TARGET_USER=`) |
| CPU/RAM | 8 vCPU / 16 GB recomendado; funciona con menos (ver “Optimizar”) |
| Red | salida a Internet y una red host-only para el cliente |
| Extra | snapshot de la VM limpia |

### 1. Copiar el instalador

```bash
git clone https://github.com/<usuario>/mcp-gateway.git ~/mcp-gateway
cd ~/mcp-gateway
```

### 2. Instalar

```bash
sudo bash install_mcp_gateway_v2.sh -y all
sudo reboot
```

`all` instala el sistema, Docker, los MCP, los extras del SOC y ajusta los
límites a la RAM real. Sin `-y`, el script muestra qué va a hacer y pide
confirmación una sola vez.

Fases:

| Fase | Qué hace |
|---|---|
| `all` | todo lo siguiente, en orden (por defecto) |
| `system` | paquetes base, servicios y sysctl (no toca la red) |
| `docker` | instala Docker CE |
| `mcp` | Node, venvs, backends, Docker MCP Gateway y extras |
| `extras` | solo Robin, Cisco Secure Access, Cisco Secure Email y GTI; repetible |
| `optimizar` | ajusta límites de contenedores a RAM y CPU; repetible |
| `verify` | comprueba el gateway y los backends |
| `status` | estado resumido |

Variables opcionales:

| Variable | Uso |
|---|---|
| `GATEWAY_BIND` | IP donde escucha el gateway |
| `TARGET_USER` | usuario dueño de los servicios |
| `MCP_INSTALL_SHA256` | SHA-256 esperado del instalador base (recomendado) |
| `MCP_INSTALL_URL` | URL alternativa del instalador base |
| `CISCO_EMAIL_REPO`, `CISCO_EMAIL_REF` | repositorio y commit de Cisco Secure Email |
| `ASSUME_YES=1` | equivale a `-y` |

El log completo queda en `/opt/mcp-install.log`.

### 3. Verificar tras el reinicio

```bash
sudo /opt/mcp/bin/mcp-status.sh
sudo bash install_mcp_gateway_v2.sh verify
```

Criterios de aceptación:

* `mcp-gateway` activo; contenedores `remnux`, `ghidra-mcp` y `r2-mcp` arriba.
* Backends en `127.0.0.1`; solo `8811` en la interfaz elegida.
* `/health` devuelve `200`; `/mcp` sin token devuelve `401`.

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://<ip-gateway>:8811/health   # 200
curl -s -o /dev/null -w '%{http_code}\n' http://<ip-gateway>:8811/mcp      # 401
```

## Backends que necesitan credenciales

Se instalan y quedan **fuera del perfil** hasta que exista su archivo. El
script no crea, lee en pantalla ni imprime credenciales.

| Backend | Archivo en `/opt/mcp/env/` | Variables | Puerto | Reactivar con |
|---|---|---|---|---|
| CrowdStrike Falcon | `falcon.credentials` | `FALCON_CLIENT_ID`, `FALCON_CLIENT_SECRET`, `FALCON_BASE_URL` | 8400 | `mcp` |
| Palo Alto PAN-OS (un firewall) | `palo.credentials` | `PANOS_HOST`, `PANOS_API_KEY` | 8600 | `mcp` |
| Palo Alto PAN-OS (varios) | `palo-firewalls.json` | — | 8600 | `mcp` |
| Cisco Secure Access | `cisco.credentials` | `SECURE_ACCESS_API_KEY`, `SECURE_ACCESS_API_SECRET` | 8500 | `extras` |
| Cisco Secure Email | `cisco-email.env` | ver `cisco-email.env.example` | 9100 | `extras` |
| Google Threat Intelligence | `gti.credentials` | `VT_APIKEY` | alojado | `extras` |

```bash
sudo nano /opt/mcp/env/cisco.credentials     # permisos 0600
sudo bash install_mcp_gateway_v2.sh extras
```

Notas:

* **Falcon** corre en modo solo lectura.
* **Palo-MCP** usa la XML API del firewall o Panorama. Usa una cuenta de solo lectura.
* **GTI** no corre en la VM: el gateway apunta al servicio alojado por Google.
  La VM necesita salida HTTPS a `virustotal.com` (revisa proxy y CA corporativa).
* **Robin** no necesita credenciales, pero sí salida a Tor desde la VM.

## Optimizar

La fase `optimizar` (incluida en `all`) mide RAM, swap y CPU y ajusta los
contenedores:

| RAM host | Perfil | Ghidra | JVM | REMnux | r2 |
|---|---|---|---|---|---|
| ≥ 14 GB | alto | 6 GB | `-Xmx4096m` | 2 GB | 1 GB |
| 7–14 GB | medio | 4 GB | `-Xmx3072m` | 2 GB | 768 MB |
| < 7 GB | bajo | 2.5 GB | `-Xmx1536m` | 1 GB | 512 MB |

Si cambias la RAM de la VM, repítela: `sudo bash install_mcp_gateway_v2.sh optimizar`.

## Cliente AI

```bash
sudo /opt/mcp/bin/mcp-client-config.sh
```

Copia la salida al cliente. Para Kiro (`.kiro/settings/mcp.json`):

```json
{
  "mcpServers": {
    "mcp-gateway": {
      "url": "http://<ip-gateway>:8811/mcp",
      "headers": { "Authorization": "Bearer <GATEWAY_TOKEN>" }
    }
  }
}
```

* El cliente ve en un solo MCP las herramientas de todos los backends listos.
* Mantén la aprobación manual de herramientas.
* No subas el token a ningún repositorio.

## x64dbg y la VM Windows

El MCP de x64dbg corre en la VM del gateway (`127.0.0.1:8300`), pero la
depuración ocurre en una VM Windows aislada con x64dbg y el plugin
`x64dbg-automate` en modo remoto (puertos `27066` y `27067`, abiertos solo para
la IP de la VM del gateway). Sin esa VM, el MCP responde pero no puede depurar.

## Operación

```bash
sudo /opt/mcp/bin/mcp-status.sh
sudo /opt/mcp/bin/mcp-token.sh            # muestra los tokens
systemctl is-active mcp-gateway remnux-mcp darknet-mcp x64dbg-mcp \
                    robin-mcp cisco-mcp cisco-email-mcp
journalctl -u mcp-gateway -f
docker ps -a
ss -lntp | grep -E ':(3001|8000|8300|8400|8500|8600|8765|8800|8811|9000|9100)\b'
```

| Síntoma | Qué revisar |
|---|---|
| Fase detenida | `tail -80 /opt/mcp-install.log` |
| “Los parches ya no aplican” | el instalador base cambió; no se ejecutó nada |
| Gateway no arranca | `journalctl -u mcp-gateway -n 80` |
| Backend caído | `journalctl -u <servicio>` o `docker logs <nombre>` |
| `401` con token | `sudo /opt/mcp/bin/mcp-token.sh` |
| Perfil incompleto | `sudo bash install_mcp_gateway_v2.sh extras` |

## Versiones

`versions.lock` guarda las versiones de referencia. Para actualizar una,
cámbiala ahí y en la constante correspondiente al inicio del script (o pásala
como variable de entorno, por ejemplo `FALCON_VERSION=...`).
