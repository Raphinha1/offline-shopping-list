#!/usr/bin/env bash
# Laboratorio de firewall para el pipeline de CI/CD.
#
# Crea tres network namespaces (cliente, firewall y servidor), sirve la
# aplicación web compilada detrás del firewall y comprueba tres cosas:
#   1. Solo el puerto de la aplicación (8080) es alcanzable.
#   2. Un escaneo de puertos rápido hace que el firewall bloquee al origen.
#   3. El bloqueo expira solo.
#
# No toca las reglas del equipo: todo ocurre dentro de namespaces con el
# prefijo "lab-" y se elimina al terminar, también si algo falla.
#
# Uso (como root):
#   APP_DIR=apps/web/dist bash infra/firewall/lab.sh
#
# Variables opcionales:
#   APP_DIR          Carpeta que se sirve en el puerto 8080 (por defecto, una página mínima).
#   BLOCK_SECONDS    Duración del bloqueo en segundos (por defecto 60; usa 40 o más).
#   SCAN_RATE_LIMIT  Umbral de SYN nuevos por origen (por defecto 20/second).
set -euo pipefail

APP_DIR="${APP_DIR:-}"
BLOCK_SECONDS="${BLOCK_SECONDS:-60}"
SCAN_RATE_LIMIT="${SCAN_RATE_LIMIT:-20/second}"

NS_C="lab-cliente"
NS_F="lab-fw"
NS_S="lab-servidor"
IP_C="192.168.10.10"
IP_FC="192.168.10.1"
IP_FS="192.168.20.1"
IP_S="192.168.20.10"
APP_PORT=8080
OTHER_PORT=9090
TMP_APP=""
FW=(ip netns exec "$NS_F" iptables)

log()  { printf '\n==> %s\n' "$*"; }
pass() { printf '    OK: %s\n' "$*"; }
fail() { printf '    FALLO: %s\n' "$*" >&2; exit 1; }

if [ "$(id -u)" -ne 0 ]; then
  echo "Ejecuta este script como root (sudo)." >&2
  exit 2
fi
for cmd in ip iptables nmap curl python3; do
  command -v "$cmd" >/dev/null || { echo "Falta el comando: $cmd" >&2; exit 2; }
done

destroy_lab() {
  ip netns pids "$NS_S" 2>/dev/null | xargs -r kill 2>/dev/null || true
  for ns in "$NS_C" "$NS_F" "$NS_S"; do
    ip netns del "$ns" 2>/dev/null || true
  done
  for link in vl-c vl-s; do
    ip link del "$link" 2>/dev/null || true
  done
}

cleanup() {
  local status=$?
  set +e
  if [ "$status" -ne 0 ] && ip netns list 2>/dev/null | grep -q "^$NS_F"; then
    echo
    echo "--- Estado del firewall al fallar ---"
    "${FW[@]}" -S 2>&1
    "${FW[@]}" -L FORWARD -n -v --line-numbers 2>&1
    ip netns exec "$NS_F" cat /proc/net/xt_recent/ESCANEO 2>&1
  fi
  destroy_lab
  [ -n "$TMP_APP" ] && rm -rf "$TMP_APP"
  exit "$status"
}
trap cleanup EXIT

is_listening() {
  local out
  out="$(ip netns exec "$NS_S" ss -ltn)"
  grep -q ":$1 " <<<"$out"
}

# Imprime el código HTTP, o 000 si la conexión no se completó.
http_code() {
  ip netns exec "$NS_C" curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://$IP_S:$1/" || true
}

modprobe -a xt_recent xt_hashlimit xt_conntrack 2>/dev/null || true
destroy_lab

log "Fase 1: topología (cliente - firewall - servidor)"
ip netns add "$NS_C"
ip netns add "$NS_F"
ip netns add "$NS_S"
ip link add vl-c type veth peer name vl-fw-c
ip link add vl-s type veth peer name vl-fw-s
ip link set vl-c netns "$NS_C"
ip link set vl-fw-c netns "$NS_F"
ip link set vl-fw-s netns "$NS_F"
ip link set vl-s netns "$NS_S"
ip -n "$NS_C" addr add "$IP_C/24" dev vl-c
ip -n "$NS_F" addr add "$IP_FC/24" dev vl-fw-c
ip -n "$NS_F" addr add "$IP_FS/24" dev vl-fw-s
ip -n "$NS_S" addr add "$IP_S/24" dev vl-s
for pair in "$NS_C:vl-c" "$NS_F:vl-fw-c" "$NS_F:vl-fw-s" "$NS_S:vl-s"; do
  ip -n "${pair%%:*}" link set "${pair##*:}" up
done
ip -n "$NS_C" route add default via "$IP_FC"
ip -n "$NS_S" route add default via "$IP_FS"
ip netns exec "$NS_F" sysctl -qw net.ipv4.ip_forward=1

if [ -z "$APP_DIR" ] || [ ! -d "$APP_DIR" ]; then
  TMP_APP="$(mktemp -d)"
  echo '<h1>Servidor detras del firewall</h1>' > "$TMP_APP/index.html"
  APP_DIR="$TMP_APP"
fi
ip netns exec "$NS_S" python3 -m http.server "$APP_PORT" --bind "$IP_S" --directory "$APP_DIR" >/dev/null 2>&1 &
ip netns exec "$NS_S" python3 -m http.server "$OTHER_PORT" --bind "$IP_S" --directory "$APP_DIR" >/dev/null 2>&1 &
for _ in $(seq 1 20); do
  if is_listening "$APP_PORT" && is_listening "$OTHER_PORT"; then break; fi
  sleep 0.5
done
is_listening "$APP_PORT" || fail "El servidor del puerto $APP_PORT no quedó escuchando."
is_listening "$OTHER_PORT" || fail "El servidor del puerto $OTHER_PORT no quedó escuchando."

[ "$(http_code "$APP_PORT")" = "200" ] || fail "Sin reglas, el puerto $APP_PORT debería responder."
[ "$(http_code "$OTHER_PORT")" = "200" ] || fail "Sin reglas, el puerto $OTHER_PORT debería responder."
pass "sin reglas, el cliente llega a los dos puertos a través del firewall"

log "Fase 2: política DROP, solo se permite el puerto $APP_PORT"
"${FW[@]}" -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
"${FW[@]}" -A FORWARD -s 192.168.10.0/24 -d "$IP_S" -p tcp --dport "$APP_PORT" -m conntrack --ctstate NEW -j ACCEPT
"${FW[@]}" -A FORWARD -s 192.168.10.0/24 -d "$IP_S" -p tcp --dport "$OTHER_PORT" -m conntrack --ctstate NEW -j ACCEPT
"${FW[@]}" -P FORWARD DROP

[ "$(http_code "$APP_PORT")" = "200" ] || fail "El puerto $APP_PORT permitido no responde."
[ "$(http_code "$OTHER_PORT")" != "200" ] || fail "El puerto $OTHER_PORT debería estar bloqueado."
scan_out="$(ip netns exec "$NS_C" nmap -Pn -sS -p "$APP_PORT,$OTHER_PORT" --max-retries 1 -oG - "$IP_S")"
grep -q "$APP_PORT/open/" <<<"$scan_out" || fail "nmap debería ver el puerto $APP_PORT abierto."
grep -q "$OTHER_PORT/filtered/" <<<"$scan_out" || fail "nmap debería ver el puerto $OTHER_PORT filtrado."
pass "el puerto $APP_PORT está abierto y el $OTHER_PORT aparece filtrado"

log "Fase 3: detección de escaneos (hashlimit + recent)"
"${FW[@]}" -N ESCANEO_BLOQUEO
"${FW[@]}" -A ESCANEO_BLOQUEO -m recent --name ESCANEO --set -j DROP
"${FW[@]}" -I FORWARD 1 -m recent --name ESCANEO --rcheck --seconds "$BLOCK_SECONDS" -j DROP
"${FW[@]}" -I FORWARD 2 -p tcp --syn -m hashlimit --hashlimit-name escaneo --hashlimit-mode srcip --hashlimit-above "$SCAN_RATE_LIMIT" -j ESCANEO_BLOQUEO
"${FW[@]}" -S FORWARD | grep -q 'ESCANEO_BLOQUEO' || fail "La regla de detección no quedó instalada."

scan_timeout=$(( BLOCK_SECONDS / 2 ))
[ "$scan_timeout" -le 30 ] || scan_timeout=30
ip netns exec "$NS_C" nmap -Pn -sS -T4 -p 1-1000 --max-retries 1 --host-timeout "${scan_timeout}s" "$IP_S" >/dev/null 2>&1 || true

recent_list="$(ip netns exec "$NS_F" cat /proc/net/xt_recent/ESCANEO 2>/dev/null || true)"
grep -q "$IP_C" <<<"$recent_list" || fail "El firewall no marcó la IP $IP_C como origen del escaneo."
[ "$(http_code "$APP_PORT")" != "200" ] || fail "El origen escaneador debería estar bloqueado."
pass "el escaneo fue detectado y el cliente quedó bloqueado, incluso hacia el puerto $APP_PORT"

log "Fase 4: el bloqueo expira solo ($BLOCK_SECONDS s)"
sleep $(( BLOCK_SECONDS + 2 ))
[ "$(http_code "$APP_PORT")" = "200" ] || fail "El bloqueo debería haber expirado."
pass "pasado el tiempo, el cliente vuelve a acceder al puerto $APP_PORT"

log "Laboratorio completado: todas las comprobaciones pasaron"
