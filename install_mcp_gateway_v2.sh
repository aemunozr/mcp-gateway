#!/usr/bin/env bash
# =============================================================================
#  MCP SOC - instalador unico con Docker MCP Gateway (v2)
#
#  Envuelve el instalador oficial de MCP Malware Lab (aemunozr/mcp-malware-lab),
#  fijado a un commit, lo parchea y lo ejecuta. Despues agrega los MCP del SOC
#  que el instalador oficial no trae (fase "extras"). Kiro se conecta a un unico
#  endpoint agregado:  http://<ip>:8811/mcp  (Bearer token del gateway).
#
#  Cambios respecto a la v1:
#    - Instalador oficial fijado al commit fde2aa8 (no depende de "main").
#    - Versiones fijadas segun el servidor de referencia (ver versions.lock):
#      imagenes Docker por digest, Node, @remnux/mcp-server, supergateway,
#      darknet-mcp-server, falcon-mcp, x64dbg_automate, Palo-MCP por commit.
#    - HexStrike excluido.
#    - Cisco Secure Access: repo CiscoDevNet (commit fijado), puerto 8500, token.
#    - GTI: servicio alojado por Google (cabecera x-apikey), sin proceso local.
#    - Robin (contenedor, modo mcp), Cisco Email (repo propio via CISCO_EMAIL_REPO).
#    - Palo-MCP acepta firewalls.json (multi-firewall).
#    - El gateway escucha en la interfaz host-only (autodetectada) o en GATEWAY_BIND.
#
#  Se mantiene de la v1: no toca la red del host, sin firewall del host (ufw y fail2ban no se instalan),
#  entorno grafico conservado, fase "optimizar" que ajusta los limites a la RAM y CPU reales,
#  psutil 6.1.1 y venv de angr aparte, HOME del gateway en
#  /opt/mcp/docker-mcp-gateway/home.
#
#  Requisito: root. El instalador oficial se descarga, se parchea y se ejecuta.
#
#  Uso:
#    sudo bash install_mcp_gateway_v2.sh [-y|--yes] [fase] [compose|off]
#
#  Variables:
#    MCP_INSTALL_URL     URL alternativa del instalador oficial.
#    MCP_INSTALL_SHA256  SHA-256 esperado del instalador (recomendado).
#    TARGET_USER         Usuario dueno de los servicios (autodetectado).
#    GATEWAY_BIND        IP donde escucha el gateway. Sin definir, se detecta la IP de
#                        la interfaz que no tiene la ruta por defecto (host-only);
#                        si no hay una sola candidata, el script aborta.
#    CISCO_EMAIL_REPO    Repositorio de Cisco Email (por defecto aemunozr/ces-mcp, publico).
#    CISCO_EMAIL_REF     Commit de Cisco Email (por defecto c598a2d).
#    ASSUME_YES=1        Equivale a -y.
#
#  Credenciales (el usuario las crea; este script no las lee ni las imprime):
#    /opt/mcp/env/falcon.credentials      FALCON_CLIENT_ID, FALCON_CLIENT_SECRET, FALCON_BASE_URL
#    /opt/mcp/env/cisco.credentials       SECURE_ACCESS_API_KEY, SECURE_ACCESS_API_SECRET
#    /opt/mcp/env/palo.credentials        PANOS_HOST, PANOS_API_KEY  (un firewall)
#    /opt/mcp/env/palo-firewalls.json     varios firewalls (alternativa)
#    /opt/mcp/env/gti.credentials         VT_APIKEY
#    /opt/mcp/env/cisco-email.env         variables del .env.example de Cisco Email
# =============================================================================
set -Eeuo pipefail

RED='\033[1;31m'; GREEN='\033[1;32m'; YELLOW='\033[1;33m'; BLUE='\033[1;34m'; NC='\033[0m'
info(){ printf '%b[INFO]%b %s\n' "$BLUE" "$NC" "$*"; }
ok(){   printf '%b[ OK ]%b %s\n' "$GREEN" "$NC" "$*"; }
warn(){ printf '%b[WARN]%b %s\n' "$YELLOW" "$NC" "$*"; }
die(){  printf '%b[ERROR]%b %s\n' "$RED" "$NC" "$*" >&2; exit 1; }
trap 'die "Fallo inesperado en la linea $LINENO."' ERR

usage(){
  cat <<'EOF'
Uso: sudo bash install_mcp_gateway_v2.sh [-y|--yes] [fase]

Fases:
  all       lab completo con Docker MCP Gateway y extras (por defecto)
  system    paquetes base, servicios y sysctl (no toca la red)
  docker    instala Docker CE
  mcp       Node, venvs, backends y Docker MCP Gateway (incluye extras)
  extras    solo los MCP del SOC (Robin, Cisco, GTI, Cisco Email); repetible
  optimizar mide RAM, swap y CPU y ajusta los limites de los contenedores; conserva
            el entorno grafico y elimina ufw y fail2ban. Va incluida en "all"; repetible
  verify    comprueba el gateway y los backends
  status    estado resumido (mcp-status.sh del lab)

Opciones:
  -y, --yes   No pedir confirmacion (automatizacion/CI).
  -h, --help  Mostrar esta ayuda.

Variables:
  MCP_INSTALL_URL, MCP_INSTALL_SHA256, TARGET_USER, GATEWAY_BIND,
  CISCO_EMAIL_REPO (por defecto aemunozr/ces-mcp), CISCO_EMAIL_REF (c598a2d), ASSUME_YES=1

Despues de instalar:
  sudo /opt/mcp/bin/mcp-client-config.sh    configuracion para Kiro
  sudo /opt/mcp/bin/mcp-status.sh           estado de servicios y gateway

Si agregas credenciales despues, ejecuta solo:  sudo bash install_mcp_gateway_v2.sh extras

Ejemplos:
  sudo bash install_mcp_gateway_v2.sh -y all
  sudo bash install_mcp_gateway_v2.sh extras
  sudo bash install_mcp_gateway_v2.sh verify
EOF
}

# ---------------------------------------------------------------------------
# Constantes y versiones fijadas (ver versions.lock)
# ---------------------------------------------------------------------------
PREFIX="/opt/mcp"
BIN="$PREFIX/bin"
WORKDIR="/opt/mcp-installer"
ENVDIR="$PREFIX/env"
SECRETS="$PREFIX/secrets"
CONF="$PREFIX/config"
NODE_DIR="$PREFIX/node"
GWHOME="$PREFIX/docker-mcp-gateway/home"
SERVERDIR="$GWHOME/.docker/mcp/catalogs/mcp-gateway"
OLD_SERVERDIR="$GWHOME/.docker/mcp/catalogs/malware-lab"
VENV_CISCO="$PREFIX/venvs/cisco"
VENV_CE="$PREFIX/venvs/cisco-email"
CISCO_DIR="$PREFIX/cisco-secure-access"
CE_DIR="$PREFIX/cisco-email-mcp"

OFFICIAL_COMMIT="${OFFICIAL_COMMIT:-fde2aa8d4950ee5bc71bbcf5c135e8be7fe350d1}"

# Imagenes Docker (servidor de referencia)
DIGEST_REMNUX="${DIGEST_REMNUX:-sha256:880089abf02feb5240607545ab601e2d97d7b1c213d6341aa2e7ce356f65c8c2}"
DIGEST_RADARE2="${DIGEST_RADARE2:-sha256:a483a3ae478c529449201b7f8d5f4c69c82beff191a47d493d58ef291ed224c4}"
DIGEST_GHIDRA="${DIGEST_GHIDRA:-sha256:f433dd622b4b1c9637476a6ad4bde310ae63b661838c50eaf7d62a8402e73fa9}"
DIGEST_ROBIN="${DIGEST_ROBIN:-sha256:579aae11b9100078ecd0d700f4057117e3ded6f37a37d7dfdf773bfcceded5c0}"

# Paquetes
NODE_VERSION="${NODE_VERSION:-22.23.4}"
REMNUX_MCP_VERSION="${REMNUX_MCP_VERSION:-0.1.84}"
SUPERGATEWAY_VERSION="${SUPERGATEWAY_VERSION:-4.2.1}"
DARKNET_VERSION="${DARKNET_VERSION:-0.1.1}"
FALCON_VERSION="${FALCON_VERSION:-0.20.2}"
X64DBG_VERSION="${X64DBG_VERSION:-0.9.2}"
PALO_COMMIT="${PALO_COMMIT:-27ce953}"

# MCP del SOC (extras)
CISCO_REPO="${CISCO_REPO:-https://github.com/CiscoDevNet/secure-access-mcp-community.git}"
CISCO_COMMIT="${CISCO_COMMIT:-cd67003}"
CISCO_PORT="${CISCO_PORT:-8500}"
ROBIN_PORT="${ROBIN_PORT:-9000}"
CE_PORT="${CE_PORT:-9100}"
GTI_URL="${GTI_URL:-https://www.virustotal.com/api/v3/agentspace/mcp/}"
CISCO_EMAIL_REPO="${CISCO_EMAIL_REPO:-https://github.com/aemunozr/ces-mcp.git}"
CISCO_EMAIL_REF="${CISCO_EMAIL_REF:-c598a2d}"

export OFFICIAL_COMMIT DIGEST_REMNUX DIGEST_RADARE2 DIGEST_GHIDRA DIGEST_ROBIN \
       NODE_VERSION REMNUX_MCP_VERSION SUPERGATEWAY_VERSION DARKNET_VERSION \
       FALCON_VERSION X64DBG_VERSION PALO_COMMIT

# ---------------------------------------------------------------------------
# Argumentos
# ---------------------------------------------------------------------------
case "${ASSUME_YES:-0}" in
  1|true|TRUE|yes|YES|y|Y|si|SI) ASSUME_YES=1 ;;
  *) ASSUME_YES=0 ;;
esac
ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes) ASSUME_YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; while [[ $# -gt 0 ]]; do ARGS+=("$1"); shift; done ;;
    -*) die "Opcion desconocida: $1 (usa --help)" ;;
    *) ARGS+=("$1"); shift ;;
  esac
done

if [[ ${#ARGS[@]} -eq 0 ]]; then
  ARGS=(all)
fi
PHASE="${ARGS[0]}"
case "$PHASE" in
  all|system|docker|mcp|extras|optimizar|verify|status) ;;
  *) die "Fase invalida: '$PHASE'. Usa: all|system|docker|mcp|extras|optimizar|verify|status" ;;
esac
if [[ ${#ARGS[@]} -gt 2 ]]; then
  die "Demasiados argumentos: ${ARGS[*]}"
fi
COMPOSE_ARG=""
if [[ ${#ARGS[@]} -eq 2 ]]; then
  case "$PHASE" in
    all|system|docker|mcp) ;;
    *) die "Solo las fases del lab aceptan el segundo argumento compose|off" ;;
  esac
  case "${ARGS[1]}" in
    compose|off) die "El modo compose no esta soportado en la v2 (el compose oficial usa otro repo de Cisco y otras imagenes)." ;;
    *) die "Segundo argumento invalido: '${ARGS[1]}'. Usa: compose|off" ;;
  esac
fi

[[ $EUID -eq 0 ]] || die "Ejecuta como root: sudo bash $0 ${ARGS[*]}"

# ---------------------------------------------------------------------------
# Usuario destino
# ---------------------------------------------------------------------------
if [[ -z "${TARGET_USER:-}" ]]; then
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]] && id -u "$SUDO_USER" >/dev/null 2>&1; then
    TARGET_USER="$SUDO_USER"
  elif id -u analyzer >/dev/null 2>&1; then
    TARGET_USER="analyzer"
  else
    TARGET_USER="$(awk -F: '$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false)$/ {print $1; exit}' /etc/passwd)"
  fi
fi
[[ -n "${TARGET_USER:-}" ]] || die "No se pudo detectar un usuario destino; define TARGET_USER=..."
export TARGET_USER
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"

# ---------------------------------------------------------------------------
# Utilidades
# ---------------------------------------------------------------------------
have_cmd(){ command -v "$1" >/dev/null 2>&1; }

APT_UPDATED=0
apt_update_once(){
  if [[ "$APT_UPDATED" -eq 0 ]]; then
    apt-get update -qq || die "apt-get update fallo (revisa la conexion a red)"
    APT_UPDATED=1
  fi
}
apt_install(){
  apt_update_once
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" \
    || die "No se pudo instalar: $*"
}

# Devuelve 0 si el archivo existe y todas las claves tienen valor (no imprime valores).
have_creds(){ # archivo clave1 [clave2 ...]
  local f="$1" k; shift
  [[ -r "$f" ]] || return 1
  for k in "$@"; do
    grep -qE "^[[:space:]]*${k}=.+" "$f" || return 1
  done
  return 0
}

# ---------------------------------------------------------------------------
# Interfaz del gateway: sin GATEWAY_BIND, se usa la unica IP que no este en la
# interfaz de la ruta por defecto (la red host-only). Si hay 0 o varias, aborta.
# shortcut: se detecta una sola vez al instalar; si esa IP cambia, repetir la fase mcp.
# ---------------------------------------------------------------------------
detect_hostonly(){
  local def
  def="$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  ip -4 -o addr show scope global \
    | awk -v def="$def" '$2!=def && $2!~/^(docker|br-|veth|virbr)/ {split($4,a,"/"); print a[1]}'
}
if [[ -z "${GATEWAY_BIND:-}" && ( "$PHASE" == "all" || "$PHASE" == "mcp" ) ]]; then
  mapfile -t CANDIDATAS < <(detect_hostonly)
  if [[ ${#CANDIDATAS[@]} -eq 1 ]]; then
    GATEWAY_BIND="${CANDIDATAS[0]}"
    info "GATEWAY_BIND detectado: $GATEWAY_BIND (interfaz sin ruta por defecto)"
  else
    die "No pude elegir la interfaz host-only (candidatas: ${CANDIDATAS[*]:-ninguna}). Indica GATEWAY_BIND=<ip> (0.0.0.0 para todas)."
  fi
fi
export GATEWAY_BIND="${GATEWAY_BIND:-0.0.0.0}"

# ---------------------------------------------------------------------------
# Confirmacion (una sola vez, antes de cualquier cambio)
# ---------------------------------------------------------------------------
if [[ "$ASSUME_YES" -eq 0 && ( "$PHASE" != "verify" && "$PHASE" != "status" ) ]]; then
  if [[ ! -t 0 ]]; then
    die "Sin terminal interactiva. Usa -y (o ASSUME_YES=1) para automatizar la instalacion."
  fi
  cat <<EOF
Se va a:
  - ejecutar la fase: $PHASE (red del host intacta; sin firewall del host; entorno grafico conservado)
  - instalar el Docker MCP Gateway como unica capa de acceso (puerto 8811, bind ${GATEWAY_BIND:-0.0.0.0})
  - sin nginx ni TLS: el gateway usa HTTP con token Bearer
  - instalador oficial fijado al commit ${OFFICIAL_COMMIT:0:7}
EOF
  ANSWER=""
  read -r -p "Continuar? [s/N] " ANSWER || ANSWER=""
  case "${ANSWER,,}" in
    s|si|y|yes) ;;
    *) warn "Instalacion cancelada."; exit 0 ;;
  esac
fi

# ---------------------------------------------------------------------------
# Fase: lab (descarga, parcheo y ejecucion del instalador oficial)
# ---------------------------------------------------------------------------
phase_lab(){
  command -v curl >/dev/null 2>&1 || apt_install curl
  command -v python3 >/dev/null 2>&1 || apt_install python3
  case "$PHASE" in
    all|system|mcp)
      python3 -c 'import ensurepip' >/dev/null 2>&1 || apt_install python3-venv python3-pip
      ;;
  esac

  local RAW_URL SOURCE
  RAW_URL="${MCP_INSTALL_URL:-https://raw.githubusercontent.com/aemunozr/mcp-malware-lab/${OFFICIAL_COMMIT}/install.sh}"
  SOURCE="$WORKDIR/install.sh"
  install -d -m 0755 "$WORKDIR"

  info "Descargando instalador oficial MCP Malware Lab (commit ${OFFICIAL_COMMIT:0:7})..."
  curl --fail --location --silent --show-error --retry 3 --connect-timeout 15 \
    "$RAW_URL" -o "$SOURCE.download" \
    || die "No se pudo descargar $RAW_URL"
  [[ -s "$SOURCE.download" ]] || die "La descarga del instalador oficial quedo vacia."

  if [[ -n "${MCP_INSTALL_SHA256:-}" ]]; then
    info "Verificando SHA-256 del instalador..."
    printf '%s  %s\n' "$MCP_INSTALL_SHA256" "$SOURCE.download" | sha256sum -c - >/dev/null \
      || die "El SHA-256 del instalador no coincide. Se aborta sin ejecutar."
    ok "SHA-256 verificado."
  else
    warn "Sin MCP_INSTALL_SHA256: la integridad se apoya solo en el commit fijado."
  fi

  grep -q 'phase_system' "$SOURCE.download" \
    || die "El archivo descargado no parece el instalador oficial (URL cambiada o error HTML)."

  # Palo-MCP con varios firewalls: si existe palo-firewalls.json, el servicio recibe su ruta.
  install -d -m 0755 "$ENVDIR"
  if [[ -s "$ENVDIR/palo-firewalls.json" ]]; then
    ( umask 077; printf 'PANOS_FIREWALLS_CONFIG=%s\n' "$ENVDIR/palo-firewalls.json" > "$ENVDIR/palo-fw.env" )
  fi

  info "Aplicando ajustes: red del host intacta, versiones fijadas, Palo-MCP, sin HexStrike..."
  python3 - "$SOURCE.download" "$SOURCE" <<'PY' || die "Los parches ya no aplican al instalador actual; no se ejecuto nada."
from pathlib import Path
import os
import re
import sys

E = os.environ
src, dst = map(Path, sys.argv[1:])
s = src.read_text(encoding='utf-8')

def sub_once(pattern, replacement, label, flags=0):
    global s
    s2, n = re.subn(pattern, lambda _m: replacement, s, count=1, flags=flags)
    if n != 1:
        raise SystemExit(f"Parche '{label}': esperaba 1 bloque y encontre {n}; se aborta sin ejecutar.")
    s = s2

def replace_once(old, new, label):
    global s
    n = s.count(old)
    if n != 1:
        raise SystemExit(f"Parche '{label}': esperaba 1 coincidencia y encontre {n}; se aborta sin ejecutar.")
    s = s.replace(old, new, 1)

def optional_sub(pattern, replacement, label, flags=0):
    global s
    s2, n = re.subn(pattern, lambda _m: replacement, s, count=1, flags=flags)
    if n == 1:
        print(f"  - {label}")
    else:
        print(f"  - AVISO: no aplicado (el instalador cambio): {label}")
    s = s2

# 0) Respetar TARGET_USER si el wrapper lo detecto.
replace_once('TARGET_USER="${SUDO_USER:-analyzer}"',
             'TARGET_USER="${TARGET_USER:-${SUDO_USER:-analyzer}}"',
             'respetar TARGET_USER')

# 1) No detectar NICs, IPs, CIDR ni consultar rutas. El gateway escucha donde indique
#    GATEWAY_BIND (por defecto todas las interfaces).
sub_once(
    r'(?ms)^# --- Interfaz host-only:.*?^# Devuelve 0 si el archivo de credenciales existe y todas las claves tienen valor\.',
    'GATEWAY_BIND="${GATEWAY_BIND:-0.0.0.0}"\n# No se detectan ni modifican interfaces, IP, DHCP, rutas o Netplan.\n# Devuelve 0 si el archivo de credenciales existe y todas las claves tienen valor.',
    'eliminar deteccion/configuracion de red del host')

# 2) Quitar el cambio de NetworkManager-wait-online.
replace_once('  systemctl disable NetworkManager-wait-online.service 2>/dev/null || true\n',
             '', 'no tocar servicios de red')

# 3) Quitar parametros sysctl TCP/IP y carga de tcp_bbr.
sub_once(
    r'(?ms)^  echo "tcp_bbr" > /etc/modules-load\.d/mcp-lab\.conf\n.*?^  sysctl --system >/dev/null\n',
    '''  cat > /etc/sysctl.d/99-mcp-lab.conf <<'EOF'
vm.swappiness = 100
vm.page-cluster = 0
vm.vfs_cache_pressure = 50
vm.dirty_background_ratio = 5
vm.dirty_ratio = 15
vm.max_map_count = 1048576
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 1024
fs.inotify.max_queued_events = 32768
kernel.pid_max = 4194304
kernel.keys.maxkeys = 1000000
kernel.keys.maxbytes = 25000000
EOF
  sysctl --system >/dev/null
''',
    'eliminar ajustes sysctl de red')

# 4) Desactivar UFW sin resetear reglas; retirar solo reglas DOCKER-USER de MCP Lab.
sub_once(
    r'(?ms)^  ufw --force reset >/dev/null 2>&1 \|\| true\n.*?^  ok "ufw:.*?\n',
    '''  ufw --force disable >/dev/null 2>&1 || true
  if [[ -f /etc/ufw/after.rules ]] && grep -q '# BEGIN DOCKER-USER (mcp-lab)' /etc/ufw/after.rules; then
    if grep -q '# END DOCKER-USER (mcp-lab)' /etc/ufw/after.rules; then
      cp -a /etc/ufw/after.rules "$BACKUP/after.rules.bak" 2>/dev/null || true
      UFW_AFTER_TMP="$(mktemp)"
      awk '
        /# BEGIN DOCKER-USER \\(mcp-lab\\)/ {skip=1; next}
        /# END DOCKER-USER \\(mcp-lab\\)/   {skip=0; next}
        !skip {print}
      ' /etc/ufw/after.rules > "$UFW_AFTER_TMP"
      cat "$UFW_AFTER_TMP" > /etc/ufw/after.rules
      rm -f "$UFW_AFTER_TMP"
    else
      warn "after.rules tiene un bloque MCP sin cierre; no se modifica"
    fi
  fi
  for IPT in iptables ip6tables; do
    command -v "$IPT" >/dev/null 2>&1 || continue
    while "$IPT" -C DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN 2>/dev/null; do
      "$IPT" -D DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN 2>/dev/null || break
    done
    while "$IPT" -C DOCKER-USER -i docker0 -j RETURN 2>/dev/null; do
      "$IPT" -D DOCKER-USER -i docker0 -j RETURN 2>/dev/null || break
    done
    while "$IPT" -C DOCKER-USER -i br-+ -j RETURN 2>/dev/null; do
      "$IPT" -D DOCKER-USER -i br-+ -j RETURN 2>/dev/null || break
    done
    while "$IPT" -C DOCKER-USER -j DROP 2>/dev/null; do
      "$IPT" -D DOCKER-USER -j DROP 2>/dev/null || break
    done
  done
  ok "Firewall: UFW deshabilitado; sin reglas restrictivas MCP en DOCKER-USER"
''',
    'permitir firewall y retirar drops MCP')

# Fail2ban desactivado.
sub_once(
    r'(?ms)^  cat > /etc/fail2ban/jail\.d/mcp-lab-sshd\.local <<.EOF.\n.*?^  systemctl enable --now fail2ban >/dev/null 2>&1 \|\| warn "fail2ban no arranco"\n',
    '  systemctl disable --now fail2ban >/dev/null 2>&1 || true\n',
    'evitar bloqueos fail2ban')

# 5) Palo-MCP desde GitHub, fijado al commit de referencia.
new_palo = '''  # Palo-MCP desde GitHub apius-tech/Palo-MCP (requiere Node >= 22.19), fijado a un commit.
  # Se compila aparte: instalar "github:..." directamente falla en npm porque
  # el "prepare" de la dependencia git no encuentra las devDependencies.
  PALO_SRC="$(mktemp -d /tmp/palo-mcp.XXXXXX)"
  if git clone -q https://github.com/apius-tech/Palo-MCP "$PALO_SRC" \\
     && git -C "$PALO_SRC" checkout -q @@PALO_COMMIT@@ \\
     && ( cd "$PALO_SRC" \\
          && "$NODE_DIR/bin/npm" install --no-fund --no-audit --include=dev \\
          && "$NODE_DIR/bin/npm" run build \\
          && "$NODE_DIR/bin/npm" pack --silent >/dev/null ) \\
     && "$NODE_DIR/bin/npm" install -g --no-fund --no-audit \\
          "$PALO_SRC"/panos-mcp-*.tgz >/dev/null; then
    ok "Palo-MCP instalado desde GitHub (commit @@PALO_COMMIT@@)"
  else
    warn "Palo-MCP no instalado; el backend Palo Alto quedara deshabilitado"
  fi
  [[ -n "$PALO_SRC" ]] && rm -rf "$PALO_SRC" || true'''.replace('@@PALO_COMMIT@@', E['PALO_COMMIT'])
replace_once('''  # Palo-MCP: paquete panos-mcp (requiere Node >= 22.19)
  "$NODE_DIR/bin/npm" install -g --no-fund --no-audit panos-mcp >/dev/null \\
    || warn "panos-mcp no instalado; el backend Palo Alto quedara deshabilitado"''',
             new_palo, 'Palo-MCP desde GitHub fijado')

# Palo: aceptar un firewall (PANOS_HOST/PANOS_API_KEY) o varios (palo-firewalls.json).
replace_once('have_creds "$ENVDIR/palo.credentials" PANOS_HOST PANOS_API_KEY; then',
             '{ have_creds "$ENVDIR/palo.credentials" PANOS_HOST PANOS_API_KEY || [[ -s "$ENVDIR/palo-firewalls.json" ]]; }; then',
             'Palo: credenciales o firewalls.json')
replace_once('EnvironmentFile=$ENVDIR/palo.env\n',
             'EnvironmentFile=$ENVDIR/palo.env\nEnvironmentFile=-$ENVDIR/palo-fw.env\n',
             'Palo: ruta de firewalls.json opcional')

# 6) psutil compatible con x64dbg-automate; angr/YARA/LIEF en su propio venv.
replace_once('''  PIP_NO_CACHE_DIR=1 "$VENV_X64/bin/pip" install -q "angr[unicorn]" yara-python lief \\
    || warn "extras angr/lief no instalados; x64dbg-automate-mcp sigue operativo"
  cat > "$PREFIX/bin/x64dbg-automate-mcp" <<EOF''',
'''  # x64dbg-automate requiere psutil <7; angr 10.x requiere psutil >=7.
  # Limpiar angr de instalaciones anteriores (ahora vive en su propio venv).
  "$VENV_X64/bin/python3" -m pip show angr >/dev/null 2>&1 \\
    && "$VENV_X64/bin/pip" uninstall -y angr >/dev/null 2>&1 || true
  "$VENV_X64/bin/python3" -m pip install -q --force-reinstall --no-deps "psutil==6.1.1" \\
    || die "No se pudo fijar psutil 6.1.1 en el venv x64dbg"
  "$VENV_X64/bin/python3" -m pip check \\
    || die "El venv x64dbg tiene dependencias incompatibles"
  VENV_ANGR="$PREFIX/venvs/angr"
  [[ -x "$VENV_ANGR/bin/python3" ]] || python3 -m venv "$VENV_ANGR" \\
    || die "No se pudo crear el venv de angr"
  PIP_NO_CACHE_DIR=1 "$VENV_ANGR/bin/pip" install -q --upgrade pip setuptools wheel \\
    || warn "No se pudieron actualizar pip/setuptools/wheel en $VENV_ANGR"
  PIP_NO_CACHE_DIR=1 "$VENV_ANGR/bin/pip" install -q "angr[unicorn]" yara-python lief \\
    || warn "angr/YARA/LIEF no instalados; x64dbg-automate-mcp sigue operativo"
  "$VENV_ANGR/bin/python3" -m pip check \\
    || warn "Revisar dependencias de angr en $VENV_ANGR"
  cat > "$PREFIX/bin/x64dbg-automate-mcp" <<EOF''',
             'separar venv angr y x64dbg')

# 6b) mcp-client-config.sh: usar GATEWAY_BIND (si no es 0.0.0.0) en vez de adivinar la IP.
replace_once(r'''IP="$(hostname -I | tr ' ' '\n' | grep -E '^192\.168\.56\.' | head -1 || true)"''',
             r'''IP="@GATEWAY_BIND@"
[[ "$IP" == "0.0.0.0" ]] && IP="$(hostname -I | tr ' ' '\n' | grep -E '^192\.168\.56\.' | head -1 || true)"''',
             'client-config: IP del gateway')
replace_once('  chmod 0755 "$PREFIX/bin/mcp-client-config.sh"\n',
             '  chmod 0755 "$PREFIX/bin/mcp-client-config.sh"\n  sed -i "s/@GATEWAY_BIND@/$GATEWAY_BIND/" "$PREFIX/bin/mcp-client-config.sh"\n',
             'client-config: sustituir IP')

# 7) Textos del gateway.
s = s.replace('(interfaz host-only)', '(todas las interfaces)')
s = s.replace('(host-only)', '(todas las interfaces)')

# 7j) HOME del gateway: /opt/mcp/docker-mcp-gateway/home
optional_sub(r'^GWHOME="\$PREFIX/home"$',
             'GWHOME="$PREFIX/docker-mcp-gateway/home"',
             'home del gateway en docker-mcp-gateway/', flags=re.M)
s = s.replace('#    /opt/mcp/home/.docker/mcp/catalogs/malware-lab',
              '#    /opt/mcp/docker-mcp-gateway/home/.docker/mcp/catalogs/malware-lab')
s = s.replace('#    /opt/mcp/home             HOME del gateway (perfil/DB del CLI)',
              '#    /opt/mcp/docker-mcp-gateway/home  HOME del gateway (perfil/DB del CLI)')
if 'GWHOME="$PREFIX/docker-mcp-gateway/home"' not in s:
    raise SystemExit('No se pudo mover el HOME del gateway a docker-mcp-gateway/home; '
                     'el instalador oficial cambio. Revisa el parche 7j.')

# 7k) Perfil, catalogo y nombre en la config de cliente: mcp-gateway (no malware-lab).
s = s.replace('malware-lab', 'mcp-gateway').replace('malware_lab', 'mcp_gateway')

# 8) Mensaje tras el reinicio.
s = s.replace(
    ' Reinicia para activar headless, zram y noatime:\n   sudo reboot\n',
    ' Reinicia para activar headless, zram y noatime:\n   sudo reboot\n\n'
    ' Tras el reinicio, systemd arranca solo los backends y el gateway\n'
    ' (unidades habilitadas). No hace falta login ni ejecutar nada;\n'
    ' comprobar con: sudo $PREFIX/bin/mcp-status.sh\n')

# ----------------------------------------------------------------------------
# Versiones fijadas (servidor de referencia, ver versions.lock)
# ----------------------------------------------------------------------------

# 9) Node fijo en vez de "ultima 22.x".
sub_once(r'(?m)^    NVER="\$\(curl .*\)"$', '    NVER="' + E['NODE_VERSION'] + '"', 'Node fijo')
replace_once('https://nodejs.org/dist/latest-v22.x/node-v${NVER}-linux-x64.tar.xz',
             'https://nodejs.org/dist/v${NVER}/node-v${NVER}-linux-x64.tar.xz',
             'URL de Node fija')

# 10) Paquetes npm fijados.
replace_once('@remnux/mcp-server supergateway >/dev/null',
             '@remnux/mcp-server@' + E['REMNUX_MCP_VERSION'] + ' supergateway@' + E['SUPERGATEWAY_VERSION'] + ' >/dev/null',
             'npm: remnux-mcp-server y supergateway fijados')
replace_once('--no-audit darknet-mcp-server >/dev/null',
             '--no-audit darknet-mcp-server@' + E['DARKNET_VERSION'] + ' >/dev/null',
             'npm: darknet-mcp-server fijado')

# 11) Paquetes Python fijados.
replace_once('"$VENV_FALCON/bin/pip" install -q falcon-mcp',
             '"$VENV_FALCON/bin/pip" install -q "falcon-mcp==' + E['FALCON_VERSION'] + '"',
             'falcon-mcp fijado')
replace_once('"$VENV_X64/bin/pip" install -q "x64dbg_automate[mcp]"',
             '"$VENV_X64/bin/pip" install -q "x64dbg_automate[mcp]==' + E['X64DBG_VERSION'] + '"',
             'x64dbg_automate fijado')

# 12) Imagenes Docker por digest, etiquetadas con el nombre original.
def pin_pull(old, repo, digest, tag, label):
    new = (f'docker pull -q {repo}@{digest} >/dev/null \\\n'
           f'    && docker tag {repo}@{digest} {repo}:{tag}')
    replace_once(old, new, label)

pin_pull('docker pull -q remnux/remnux-distro:noble >/dev/null',
         'remnux/remnux-distro', E['DIGEST_REMNUX'], 'noble', 'imagen remnux por digest')
pin_pull('docker pull -q ghcr.io/clearbluejar/pyghidra-mcp >/dev/null',
         'ghcr.io/clearbluejar/pyghidra-mcp', E['DIGEST_GHIDRA'], 'latest', 'imagen ghidra por digest')
pin_pull('docker pull -q radare/radare2 >/dev/null',
         'radare/radare2', E['DIGEST_RADARE2'], 'latest', 'imagen radare2 por digest')

# ----------------------------------------------------------------------------
# MCP que se reemplazan o se excluyen
# ----------------------------------------------------------------------------

# 13) HexStrike excluido: sin clon, sin venv, sin servicios.
replace_once('''  if [[ ! -d "$HEX_DIR/.git" ]]; then
    git clone --depth 1 https://github.com/0x4m4/hexstrike-ai.git "$HEX_DIR" \\
      || warn "no se pudo clonar hexstrike-ai"
  fi
''', '  # HexStrike excluido en esta instalacion.\n', 'excluir HexStrike (clon)')
replace_once('''  [[ -x "$VENV_HEX/bin/python3" ]] || python3 -m venv "$VENV_HEX"
  "$VENV_HEX/bin/pip" install -q --upgrade pip setuptools wheel
''', '', 'excluir HexStrike (venv)')

# 14) Cisco Secure Access: se instala desde CiscoDevNet en la fase extras.
replace_once('''  PIP_NO_CACHE_DIR=1 "$VENV_CISCO/bin/pip" install -q \\
    "git+https://github.com/sdntechforum/mcp-secure-access-community.git@main" \\
    || warn "cisco-secure-access-mcp no instalado; backend Cisco deshabilitado"
''', '  # Cisco Secure Access (CiscoDevNet) se instala en la fase extras del wrapper.\n',
             'Cisco: instalacion movida a extras')
replace_once('''warn "cisco-mcp omitido: rellena $ENVDIR/cisco.credentials y re-ejecuta 'install.sh mcp'"''',
             '''info "cisco-mcp: se configura en la fase extras (CiscoDevNet)"''',
             'Cisco: mensaje')

# 15) GTI: servicio alojado por Google; se configura en la fase extras.
replace_once('''  PIP_NO_CACHE_DIR=1 "$VENV_GTI/bin/pip" install -q gti-mcp \\
    || warn "gti-mcp no instalado; backend VirusTotal/GTI deshabilitado"
''', '  # GTI usa el servicio alojado por Google; se configura en la fase extras.\n',
             'GTI: paquete local omitido')
replace_once('''warn "gti-mcp omitido: rellena $ENVDIR/gti.credentials (VT_APIKEY) y re-ejecuta 'install.sh mcp'"''',
             '''info "gti: servicio alojado por Google, se configura en la fase extras"''',
             'GTI: mensaje')

# 16) Entorno grafico conservado y sin firewall del host.
replace_once('  systemctl set-default multi-user.target\n', '', 'conservar el entorno grafico')
replace_once(r'''  command -v snap >/dev/null 2>&1 && \
    systemctl disable --now snapd.service snapd.socket snapd.seeded.service 2>/dev/null || true
''', '', 'no deshabilitar snapd (apps del escritorio)')
replace_once('openssh-server ufw fail2ban', 'openssh-server', 'no instalar ufw ni fail2ban')

# Comprobacion: no deben quedar reglas del instalador que limiten por CIDR.
if 'ufw allow from "$LAN_CIDR"' in s or '-A DOCKER-USER -j DROP' in s:
    raise SystemExit('Quedaron reglas restrictivas de firewall en el instalador; abortado.')

dst.write_text(s, encoding='utf-8')
dst.chmod(0o755)
print('Parches aplicados: red del host intacta; sin ufw ni fail2ban; entorno grafico conservado; versiones fijadas; Palo-MCP fijado; HexStrike excluido; Cisco/GTI movidos a extras; Docker MCP Gateway conservado.')
PY

  bash -n "$SOURCE" || die "El instalador parcheado no supera bash -n; no se ejecutara."
  if grep -q 'docker-mcp gateway run' "$SOURCE"; then
    ok "Docker MCP Gateway presente en el instalador: se instalara como capa de acceso."
  else
    warn "No se encontro 'docker-mcp gateway run' en el instalador oficial; revisa que siga incluyendo el gateway."
  fi
  cp -f "$SOURCE" "$WORKDIR/install.sh.patched"
  chmod 0755 "$WORKDIR/install.sh.patched"

  cat <<EOF

Configuracion del instalador:
  - No detecta ni cambia interfaces, IP, DHCP, rutas, Netplan ni NetworkManager.
  - Sin firewall del host (ufw y fail2ban no se instalan). Entorno grafico conservado.
  - Docker MCP Gateway: unica capa de acceso (HTTP, puerto 8811, token Bearer, bind ${GATEWAY_BIND:-0.0.0.0}).
  - Versiones fijadas: Node $NODE_VERSION, @remnux/mcp-server $REMNUX_MCP_VERSION, supergateway $SUPERGATEWAY_VERSION,
    darknet-mcp-server $DARKNET_VERSION, falcon-mcp $FALCON_VERSION, x64dbg_automate $X64DBG_VERSION, Palo-MCP $PALO_COMMIT.
  - Imagenes Docker por digest: remnux, ghidra, radare2.
  - HexStrike excluido.
EOF

  info "Usuario destino de los servicios: $TARGET_USER"

  local LAB_ARGS=("$PHASE")
  # La fase "all" del instalador oficial incluye verify; los extras se aplican despues.
  if [[ -n "$COMPOSE_ARG" ]]; then
    LAB_ARGS+=("$COMPOSE_ARG")
  fi
  info "Ejecutando instalador oficial: ${LAB_ARGS[*]}"
  if ! bash "$SOURCE" "${LAB_ARGS[@]}"; then
    die "La fase '${LAB_ARGS[*]}' del instalador oficial fallo. Revisa /opt/mcp-install.log"
  fi
  ok "Fase del lab completada (${LAB_ARGS[*]})"
}

# ---------------------------------------------------------------------------
# Extras: MCP del SOC que el instalador oficial no trae
# ---------------------------------------------------------------------------
gw(){ sudo -u "$TARGET_USER" -H env HOME="$GWHOME" DOCKER_MCP_IN_CONTAINER=1 "$BIN/docker-mcp" "$@"; }

ensure_token(){ # nombre
  local n="$1"
  if [[ ! -s "$SECRETS/$n.token" ]]; then
    ( umask 077; openssl rand -hex 32 > "$SECRETS/$n.token" )
  fi
  chmod 0600 "$SECRETS/$n.token"
}

write_env(){ # archivo CLAVE nombre-del-token
  ( umask 077; printf '%s=%s\n' "$2" "$(cat "$SECRETS/$3.token")" > "$1" )
  chown "$TARGET_USER":"$TARGET_USER" "$1"
  chmod 0600 "$1"
}

write_remote_yaml(){ # nombre titulo descripcion url [cabecera valor]
  local name="$1" title="$2" desc="$3" url="$4" hdr="${5:-}" val="${6:-}"
  (
    umask 077
    {
      printf 'name: %s\n' "$name"
      printf 'title: "%s"\n' "$title"
      printf 'description: "%s"\n' "$desc"
      printf 'type: remote\nremote:\n  url: "%s"\n  transport_type: streamable-http\n' "$url"
      if [[ -n "$hdr" ]]; then
        printf '  headers:\n    %s: "%s"\n' "$hdr" "$val"
      fi
    } > "$SERVERDIR/$name.yaml"
  )
  chown "$TARGET_USER":"$TARGET_USER" "$SERVERDIR/$name.yaml"
  chmod 0600 "$SERVERDIR/$name.yaml"
}

extras_robin(){
  info "Extras: Robin (contenedor, modo mcp)"
  # shortcut: el comando de arranque sale del README de Robin, no de un despliegue verificado; confirmar con journalctl -u robin-mcp.
  if ! { docker pull -q "apurvsg/robin@${DIGEST_ROBIN}" >/dev/null \
         && docker tag "apurvsg/robin@${DIGEST_ROBIN}" apurvsg/robin:latest; }; then
    warn "Robin: no se pudo descargar la imagen por digest; se omite"
    return 0
  fi
  docker volume create robin-investigations >/dev/null 2>&1 || true
  ensure_token robin
  write_env "$ENVDIR/robin.env" ROBIN_TOKEN robin
  cat > /etc/systemd/system/robin-mcp.service <<EOF
[Unit]
Description=Robin MCP (OSINT dark web) via Supergateway
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$TARGET_USER
Group=$TARGET_USER
EnvironmentFile=$ENVDIR/robin.env
Environment=HOME=$TARGET_HOME
Environment=PATH=$NODE_DIR/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=$NODE_DIR/bin/supergateway --stdio "docker run -i --rm -v robin-investigations:/app/investigations apurvsg/robin mcp" \\
  --outputTransport streamableHttp --stateful \\
  --host 127.0.0.1 --port $ROBIN_PORT --streamableHttpPath /mcp \\
  --apiKey \${ROBIN_TOKEN}
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
KillMode=control-group

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  if systemctl enable --now robin-mcp >/dev/null 2>&1; then
    write_remote_yaml robin "Robin OSINT" "OSINT de dark web (Robin, modo mcp)" \
      "http://127.0.0.1:${ROBIN_PORT}/mcp" Authorization "Bearer $(cat "$SECRETS/robin.token")"
    touch "$CONF/robin.ready"
    ok "robin-mcp en 127.0.0.1:${ROBIN_PORT}"
    warn "Robin necesita salida a Tor desde la VM; revisa que la red lo permita"
  else
    warn "robin-mcp no arranco (journalctl -u robin-mcp)"
  fi
}

extras_cisco(){
  info "Extras: Cisco Secure Access (CiscoDevNet ${CISCO_COMMIT})"
  if ! have_creds "$ENVDIR/cisco.credentials" SECURE_ACCESS_API_KEY SECURE_ACCESS_API_SECRET; then
    warn "cisco omitido: rellena $ENVDIR/cisco.credentials y ejecuta: sudo bash $0 extras"
    return 0
  fi
  if [[ ! -d "$CISCO_DIR/.git" ]]; then
    git clone -q "$CISCO_REPO" "$CISCO_DIR" || { warn "cisco: no se pudo clonar $CISCO_REPO"; return 0; }
  fi
  git -C "$CISCO_DIR" checkout -q "$CISCO_COMMIT" || { warn "cisco: no existe el commit $CISCO_COMMIT"; return 0; }
  [[ -x "$VENV_CISCO/bin/python3" ]] || python3 -m venv "$VENV_CISCO"
  if ! PIP_NO_CACHE_DIR=1 "$VENV_CISCO/bin/pip" install -q -r "$CISCO_DIR/requirements.txt"; then
    warn "cisco: no se pudieron instalar las dependencias"
    return 0
  fi
  ensure_token cisco
  write_env "$ENVDIR/cisco.env" MCP_AUTH_TOKEN cisco
  cat > /etc/systemd/system/cisco-mcp.service <<EOF
[Unit]
Description=Cisco Secure Access MCP (CiscoDevNet, Streamable HTTP)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$TARGET_USER
Group=$TARGET_USER
WorkingDirectory=$CISCO_DIR
EnvironmentFile=$ENVDIR/cisco.credentials
EnvironmentFile=$ENVDIR/cisco.env
Environment=HOME=$TARGET_HOME
Environment=HOST=127.0.0.1
Environment=PORT=$CISCO_PORT
ExecStart=$VENV_CISCO/bin/python -m cisco_secure_access_mcp
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  if systemctl enable --now cisco-mcp >/dev/null 2>&1; then
    write_remote_yaml cisco "Cisco Secure Access" "Politicas, investigacion y reportes" \
      "http://127.0.0.1:${CISCO_PORT}/mcp" Authorization "Bearer $(cat "$SECRETS/cisco.token")"
    touch "$CONF/cisco.ready"
    ok "cisco-mcp en 127.0.0.1:${CISCO_PORT}"
  else
    warn "cisco-mcp no arranco (journalctl -u cisco-mcp)"
  fi
}

extras_cisco_email(){
  info "Extras: Cisco Email (repositorio propio)"
  if [[ -z "$CISCO_EMAIL_REPO" ]]; then
    warn "cisco-email omitido: define CISCO_EMAIL_REPO=<url git> y ejecuta: sudo bash $0 extras"
    return 0
  fi
  install -d -o "$TARGET_USER" -g "$TARGET_USER" -m 0755 "$CE_DIR"
  if [[ ! -d "$CE_DIR/.git" ]]; then
    sudo -u "$TARGET_USER" -H git clone -q "$CISCO_EMAIL_REPO" "$CE_DIR" \
      || { warn "cisco-email: no se pudo clonar el repositorio (si es privado, configura una deploy key de solo lectura para $TARGET_USER)"; return 0; }
  fi
  if [[ -n "$CISCO_EMAIL_REF" ]]; then
    sudo -u "$TARGET_USER" -H git -C "$CE_DIR" checkout -q "$CISCO_EMAIL_REF" \
      || { warn "cisco-email: no existe la referencia $CISCO_EMAIL_REF"; return 0; }
  fi
  if [[ -f "$CE_DIR/.env.example" ]]; then
    cp -f "$CE_DIR/.env.example" "$ENVDIR/cisco-email.env.example"
    chmod 0600 "$ENVDIR/cisco-email.env.example"
  fi
  if [[ ! -s "$ENVDIR/cisco-email.env" ]]; then
    warn "cisco-email: crea $ENVDIR/cisco-email.env (0600) a partir de cisco-email.env.example y ejecuta: sudo bash $0 extras"
    return 0
  fi
  chown "$TARGET_USER":"$TARGET_USER" "$ENVDIR/cisco-email.env"
  chmod 0600 "$ENVDIR/cisco-email.env"
  [[ -x "$VENV_CE/bin/python3" ]] || python3 -m venv "$VENV_CE"
  # shortcut: versiones copiadas a mano del uv.lock (no hay uv en la VM); actualizar aqui si cambia el uv.lock del repo.
  if ! PIP_NO_CACHE_DIR=1 "$VENV_CE/bin/pip" install -q "mcp[cli]==1.30.0" "httpx==0.29.0" "pydantic==2.14.4" "python-dotenv==1.2.4"; then
    warn "cisco-email: no se pudieron instalar las dependencias"
    return 0
  fi
  ensure_token ciscoemail
  write_env "$ENVDIR/ciscoemail-token.env" CISCOEMAIL_TOKEN ciscoemail
  cat > /etc/systemd/system/cisco-email-mcp.service <<EOF
[Unit]
Description=Cisco Secure Email MCP (solo lectura) via Supergateway
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$TARGET_USER
Group=$TARGET_USER
WorkingDirectory=$CE_DIR
EnvironmentFile=$ENVDIR/ciscoemail-token.env
Environment=HOME=$TARGET_HOME
Environment=CISCO_ENV_FILE=$ENVDIR/cisco-email.env
Environment=PATH=$NODE_DIR/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=$NODE_DIR/bin/supergateway --stdio "$VENV_CE/bin/python $CE_DIR/server.py" \\
  --outputTransport streamableHttp --stateful \\
  --host 127.0.0.1 --port $CE_PORT --streamableHttpPath /mcp \\
  --apiKey \${CISCOEMAIL_TOKEN}
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  if systemctl enable --now cisco-email-mcp >/dev/null 2>&1; then
    write_remote_yaml cisco-email "Cisco Secure Email" "SMA y ESA, solo lectura" \
      "http://127.0.0.1:${CE_PORT}/mcp" Authorization "Bearer $(cat "$SECRETS/ciscoemail.token")"
    touch "$CONF/cisco-email.ready"
    ok "cisco-email-mcp en 127.0.0.1:${CE_PORT}"
  else
    warn "cisco-email-mcp no arranco (journalctl -u cisco-email-mcp)"
  fi
}

extras_gti(){
  info "Extras: Google Threat Intelligence (servicio alojado)"
  if ! have_creds "$ENVDIR/gti.credentials" VT_APIKEY; then
    warn "gti omitido: rellena VT_APIKEY en $ENVDIR/gti.credentials y ejecuta: sudo bash $0 extras"
    return 0
  fi
  local key
  key="$(sed -n 's/^[[:space:]]*VT_APIKEY=//p' "$ENVDIR/gti.credentials" | head -n 1)"
  write_remote_yaml gti "Google Threat Intelligence" "Reputacion de archivos, URLs, dominios e IPs (alojado)" \
    "$GTI_URL" x-apikey "$key"
  touch "$CONF/gti.ready"
  if curl -sS -o /dev/null -m 10 https://www.virustotal.com/ 2>/dev/null; then
    ok "gti registrado ($GTI_URL)"
  else
    warn "gti registrado, pero la VM no alcanza virustotal.com por HTTPS (proxy, salida o CA corporativa)"
  fi
}

extras_profile(){
  info "Extras: reconstruyendo el perfil mcp-gateway"
  local servers=(remnux ghidra radare2 darknet x64dbg remnux-docs) extra s old_id pid
  for extra in falcon cisco palo robin cisco-email gti; do
    [[ -f "$CONF/$extra.ready" ]] && servers+=("$extra")
  done
  old_id="$(cat "$CONF/profile.id" 2>/dev/null || echo mcp_gateway)"
  # Tambien se retira el nombre antiguo (malware-lab) de instalaciones anteriores.
  for p in mcp-gateway mcp_gateway malware-lab malware_lab; do
    gw profile remove "$p" >/dev/null 2>&1 || true
  done
  local args=(profile create --name mcp-gateway)
  for s in "${servers[@]}"; do args+=(--server "file://$SERVERDIR/$s.yaml"); done
  # shortcut: el perfil viejo ya se borro; si falla la creacion se aborta sin reiniciar el gateway y se repite con "extras".
  gw "${args[@]}" >/dev/null || die "No se pudo crear el perfil mcp-gateway. Revisa: docker mcp profile list y repite: sudo bash $0 extras"
  pid="$(gw profile list --format json 2>/dev/null \
    | python3 -c 'import json,sys; print(next((p["id"] for p in json.load(sys.stdin) if p["name"]=="mcp-gateway"), ""))' 2>/dev/null || true)"
  [[ -n "$pid" ]] || pid="mcp_gateway"
  printf '%s\n' "$pid" > "$CONF/profile.id"
  if [[ "$pid" != "$old_id" && -f /etc/systemd/system/mcp-gateway.service ]]; then
    sed -i "s|--profile [^ ]*|--profile $pid|" /etc/systemd/system/mcp-gateway.service
    systemctl daemon-reload
  fi
  chown -R "$TARGET_USER":"$TARGET_USER" "$GWHOME"
  systemctl restart mcp-gateway >/dev/null 2>&1 || warn "mcp-gateway no reinicio (journalctl -u mcp-gateway -n 50)"
  sleep 5
  if systemctl is-active --quiet mcp-gateway; then
    ok "Perfil mcp-gateway con: ${servers[*]}"
  else
    warn "mcp-gateway no esta activo: journalctl -u mcp-gateway -n 50"
  fi
}

phase_extras(){
  [[ -x "$BIN/docker-mcp" ]] || die "No existe $BIN/docker-mcp. Ejecuta antes la fase mcp."
  # Instalaciones anteriores usaban el catalogo malware-lab: se renombra a mcp-gateway.
  if [[ -d "$OLD_SERVERDIR" && ! -d "$SERVERDIR" ]]; then
    mv "$OLD_SERVERDIR" "$SERVERDIR"
    info "Catalogo renombrado: malware-lab -> mcp-gateway"
  fi
  [[ -d "$SERVERDIR" ]] || die "No existe $SERVERDIR. Ejecuta antes la fase mcp."
  install -d -m 0755 "$CONF"
  extras_robin
  extras_cisco
  extras_cisco_email
  extras_gti
  extras_profile
  ok "Extras completados"
  # mcp-status.sh del instalador oficial no lista estos tres servicios.
  info "Estado (robin-mcp cisco-mcp cisco-email-mcp): $(systemctl is-active robin-mcp cisco-mcp cisco-email-mcp 2>&1 | tr '\n' ' ')"
  cat <<EOF

Credenciales pendientes (el script no las crea ni las imprime):
  $ENVDIR/falcon.credentials, cisco.credentials, palo.credentials o palo-firewalls.json,
  gti.credentials, cisco-email.env
Al agregarlas, ejecuta:  sudo bash $0 extras   (y para falcon/palo:  sudo bash $0 mcp)
EOF
}

# ---------------------------------------------------------------------------
# Optimizar: ajusta los limites a la RAM, el swap y la CPU reales; conserva el
# entorno grafico y elimina ufw y fail2ban. Se puede repetir si cambian los recursos.
# shortcut: tres perfiles fijos (alto/medio/bajo) tomados de los del instalador oficial; no mide la carga real.
# ---------------------------------------------------------------------------
phase_optimizar(){
  have_cmd docker || die "Docker no esta instalado. Ejecuta antes la fase all."
  docker inspect remnux ghidra-mcp r2-mcp >/dev/null 2>&1 \
    || die "No existen los contenedores remnux, ghidra-mcp y r2-mcp. Ejecuta antes la fase all."

  local ram_mb swap_mb cpus tier g_mem g_xmx rx_mem r2_mem g_cpus rx_cpus cur recreado=0
  ram_mb="$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)"
  swap_mb="$(awk '/SwapTotal/{print int($2/1024)}' /proc/meminfo)"
  cpus="$(nproc)"
  # El oficial clasifica una VM de 8 GB como "baja" (MemTotal queda bajo 8192); aqui el corte es 7000.
  if   (( ram_mb >= 14000 )); then tier=alto;  g_mem=6144; g_xmx=4096; rx_mem=2048; r2_mem=1024; g_cpus=3
  elif (( ram_mb >=  7000 )); then tier=medio; g_mem=4096; g_xmx=3072; rx_mem=2048; r2_mem=768;  g_cpus=2
  else                             tier=bajo;  g_mem=2560; g_xmx=1536; rx_mem=1024; r2_mem=512;  g_cpus=2
  fi
  rx_cpus=2
  (( g_cpus > cpus )) && g_cpus=$cpus
  (( rx_cpus > cpus )) && rx_cpus=$cpus
  info "Recursos: ${ram_mb} MB de RAM, ${swap_mb} MB de swap, ${cpus} CPU -> perfil ${tier}"
  info "Limites: REMnux ${rx_mem}m, radare2 ${r2_mem}m, Ghidra ${g_mem}m (JVM -Xmx${g_xmx}m)"

  docker update --memory "${rx_mem}m" --memory-swap "$((rx_mem * 2))m" --cpus "$rx_cpus" remnux >/dev/null \
    || warn "remnux: no se pudieron ajustar los limites"
  docker update --memory "${r2_mem}m" --memory-swap "$((r2_mem * 2))m" --cpus 1 r2-mcp >/dev/null \
    || warn "r2-mcp: no se pudieron ajustar los limites"

  # El -Xmx de Ghidra va en el entorno del contenedor: cambiarlo exige recrearlo (los proyectos quedan en el volumen).
  cur="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' ghidra-mcp 2>/dev/null | grep '^JAVA_OPTS=' || true)"
  if [[ "$cur" != "JAVA_OPTS=-Xmx${g_xmx}m" ]]; then
    docker rm -f ghidra-mcp >/dev/null 2>&1 || true
    docker run -d --name ghidra-mcp --restart unless-stopped \
      --memory "${g_mem}m" --memory-swap "$((g_mem * 2))m" --cpus "$g_cpus" -e JAVA_OPTS="-Xmx${g_xmx}m" \
      -p 127.0.0.1:8000:8000 \
      -v "$PREFIX/samples":/binaries:ro \
      -v "$PREFIX/ghidra/projects":/projects:rw \
      ghcr.io/clearbluejar/pyghidra-mcp \
      --transport streamable-http --host 0.0.0.0 --port 8000 --project-path /projects >/dev/null \
      && recreado=1 || warn "ghidra-mcp no arranco con los limites nuevos"
  else
    docker update --memory "${g_mem}m" --memory-swap "$((g_mem * 2))m" --cpus "$g_cpus" ghidra-mcp >/dev/null \
      || warn "ghidra-mcp: no se pudieron ajustar los limites"
  fi
  if [[ "$recreado" -eq 1 ]]; then
    systemctl restart mcp-gateway >/dev/null 2>&1 || warn "mcp-gateway no reinicio (journalctl -u mcp-gateway -n 50)"
  fi

  # Entorno grafico: el instalador oficial lo apaga al reiniciar; se deja activo.
  if systemctl cat display-manager.service >/dev/null 2>&1; then
    if [[ "$(systemctl get-default)" != "graphical.target" ]]; then
      systemctl set-default graphical.target >/dev/null 2>&1 \
        && ok "Entorno grafico conservado (graphical.target; aplica al reiniciar)"
    fi
    have_cmd snap && systemctl enable --now snapd.socket snapd.service snapd.seeded.service >/dev/null 2>&1 || true
  else
    warn "No hay gestor de pantalla (display-manager); no se toca el entorno grafico"
  fi

  # Sin firewall del host.
  systemctl disable --now ufw fail2ban >/dev/null 2>&1 || true
  if dpkg -s ufw >/dev/null 2>&1 || dpkg -s fail2ban >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq ufw fail2ban >/dev/null 2>&1 \
      && ok "ufw y fail2ban eliminados" || warn "No se pudieron eliminar ufw y fail2ban"
  fi
  ok "Optimizacion completada (perfil ${tier}). Reinicia para aplicar el entorno grafico: sudo reboot"
}

# ---------------------------------------------------------------------------
# Verificacion y estado: usan los scripts del propio lab
# ---------------------------------------------------------------------------
phase_verify(){
  local patched="$WORKDIR/install.sh.patched"
  [[ -x "$patched" ]] || die "No existe $patched. Ejecuta antes la fase all o mcp."
  if bash "$patched" verify; then
    ok "Verificacion completada"
  else
    warn "La fase verify del instalador oficial no esta disponible o fallo; se muestra el estado."
    phase_status
  fi
}

phase_status(){
  if [[ -x "$BIN/mcp-status.sh" ]]; then
    "$BIN/mcp-status.sh"
  else
    die "No existe $BIN/mcp-status.sh. Ejecuta antes la fase all o mcp."
  fi
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
case "$PHASE" in
  all)             phase_lab; phase_extras; phase_optimizar ;;
  mcp)             phase_lab; phase_extras ;;
  optimizar)       phase_optimizar ;;
  system|docker)   phase_lab ;;
  extras)          phase_extras ;;
  verify)          phase_verify ;;
  status)          phase_status ;;
esac
