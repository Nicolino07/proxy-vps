#!/usr/bin/env bash
#
# firewall.sh — Bloquea el acceso DIRECTO al origen. Solo los rangos de
# Cloudflare pueden alcanzar los puertos 80/443 publicados por Docker (NPM).
#
# ⚠️  Docker inserta sus reglas en iptables SALTÁNDOSE ufw: `ufw deny` NO
#     bloquea puertos publicados por contenedores. Por eso el filtrado real
#     de 80/443 se hace en la cadena DOCKER-USER. Este script hace ambas capas.
#
# El panel de NPM (:81) NO se filtra aquí: en docker-compose.yml está atado a
# 127.0.0.1, así que nunca sale a internet. Se accede por túnel SSH:
#     ssh -L 81:localhost:81 usuario@vps   →   http://localhost:81
#
# Uso (como root, DESPUÉS de `docker compose up -d`):
#     WAN_IF=eth0 SSH_PORT=22 sudo ./scripts/firewall.sh
# Solo refrescar las cadenas de Cloudflare, sin tocar ufw (lo usa systemd):
#     SETUP_UFW=0 sudo ./scripts/firewall.sh
#
# La interfaz pública se averigua con:  ip -o -4 route show to default
#
# Rangos: se descargan de cloudflare.com/ips-v4 y ips-v6. Si la descarga falla
# o trae algo que no es un CIDR, se usa la copia versionada en
# cloudflare/ips-v4.txt y cloudflare/ips-v6.txt. Nunca se aplica una lista vacía.
# Si Cloudflare publica rangos nuevos, el script lo avisa: actualizá esos
# archivos en el repo para que la copia de respaldo no quede vieja.
#
# Recarga sin hueco: la lista nueva se arma en CF-ORIGIN-NEW, se engancha, y
# recién entonces se reconstruye CF-ORIGIN. 80/443 nunca quedan sin filtro.
#
set -euo pipefail

WAN_IF="${WAN_IF:-eth0}"
SSH_PORT="${SSH_PORT:-22}"
SETUP_UFW="${SETUP_UFW:-1}"
CHAIN="CF-ORIGIN"
TMP_CHAIN="CF-ORIGIN-NEW"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"

if [[ $EUID -ne 0 ]]; then
  echo "Ejecutá como root (sudo)." >&2
  exit 1
fi

if [[ "$SETUP_UFW" == 1 ]]; then
  echo "==> Firewall del host (ufw): permitir SSH, denegar el resto entrante"
  ufw allow "${SSH_PORT}/tcp"
  ufw default deny incoming
  ufw default allow outgoing
  ufw --force enable
fi

# Imprime los rangos de la familia $1 (4 o 6), uno por línea.
load_ranges() {
  local fam="$1" file="$REPO_DIR/cloudflare/ips-v$1.txt" re list
  if [[ $fam == 4 ]]; then re='^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$'; else re='^[0-9a-f:]+/[0-9]{1,3}$'; fi
  # La lista de Cloudflare no termina en salto de línea: `while read` perdía el
  # último rango. Por eso se lee entera con $(...) y se filtra con grep.
  list=$(curl -fsS --max-time 15 "https://www.cloudflare.com/ips-v$fam" 2>/dev/null | tr -d '\r') || list=""
  if [[ $(grep -cE "$re" <<<"$list") -lt 5 ]] || grep -vE "$re" <<<"$list" | grep -q .; then
    echo "  ⚠️  Descarga IPv$fam fallida o inválida: uso $file" >&2
    list=$(tr -d '\r' <"$file")
  elif ! diff -q <(grep -E "$re" <<<"$list" | sort) <(grep -E "$re" "$file" | sort) >/dev/null; then
    echo "  ⚠️  Cloudflare cambió sus rangos IPv$fam: actualizá $file en el repo" >&2
  fi
  grep -E "$re" <<<"$list"
}

# Crea (o vacía) la cadena $2 y la llena: un RETURN por rango y DROP al final.
build_chain() {
  local ipt="$1" chain="$2" ranges="$3" cidr
  "$ipt" -N "$chain" 2>/dev/null || "$ipt" -F "$chain"
  while read -r cidr; do
    "$ipt" -A "$chain" -s "$cidr" -j RETURN   # es Cloudflare → seguir (se permite)
  done <<<"$ranges"
  "$ipt" -A "$chain" -j DROP                  # cualquier otro origen → descartar
}

# Deja en DOCKER-USER un único salto hacia $2 y quita los saltos hacia $3.
# Primero agrega el nuevo y después quita el viejo: nunca queda sin filtro.
# Solo tráfico público entrante a 80/443: el scoping por interfaz (-i $WAN_IF)
# evita filtrar el tráfico entre contenedores (entra por las bridges de docker).
hook() {
  local ipt="$1" to="$2" from="$3"
  local match=(-i "$WAN_IF" -p tcp -m multiport --dports 80,443)
  "$ipt" -C DOCKER-USER "${match[@]}" -j "$to" 2>/dev/null || "$ipt" -I DOCKER-USER "${match[@]}" -j "$to"
  while "$ipt" -D DOCKER-USER "${match[@]}" -j "$from" 2>/dev/null; do :; done
}

apply_family() {
  local ipt="$1" fam="$2" ranges
  ranges=$(load_ranges "$fam")
  if [[ -z "$ranges" ]]; then
    echo "  ❌ Sin rangos IPv$fam: no toco las reglas actuales" >&2
    return 1
  fi
  build_chain "$ipt" "$TMP_CHAIN" "$ranges"
  hook "$ipt" "$TMP_CHAIN" "$CHAIN"
  build_chain "$ipt" "$CHAIN" "$ranges"
  hook "$ipt" "$CHAIN" "$TMP_CHAIN"
  "$ipt" -F "$TMP_CHAIN"
  "$ipt" -X "$TMP_CHAIN"
  echo "  IPv$fam: $(grep -c . <<<"$ranges") rangos de Cloudflare + DROP"
}

echo "==> Allowlist Cloudflare en DOCKER-USER (IPv4)"
apply_family iptables 4
echo "==> Allowlist Cloudflare en DOCKER-USER (IPv6)"
apply_family ip6tables 6

echo
echo "✅ Solo Cloudflare alcanza 80/443. Panel NPM (81) solo por túnel SSH."
