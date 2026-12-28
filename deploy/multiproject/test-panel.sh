#!/usr/bin/env bash
# Checks for the web panel: login, protections, project API and SSO into a
# project's backend.   deploy/multiproject/test-panel.sh <existing-slug>
set -uo pipefail
SLUG="${1:?slug de un proyecto existente}"
MP_HOME="${MP_HOME:-$HOME/insforge-mp}"
set -a; . "$MP_HOME/core.env"; set +a
if [[ -n "${MP_DOMAIN:-}" ]]; then PANEL="https://panel.$MP_DOMAIN"; PROJ="https://$SLUG.$MP_DOMAIN"; RES=()
else PANEL="http://panel.localhost:$HTTP_PORT"; PROJ="http://$SLUG.localhost:$HTTP_PORT"
  RES=(--resolve "panel.localhost:$HTTP_PORT:127.0.0.1" --resolve "$SLUG.localhost:$HTTP_PORT:127.0.0.1"); fi
JAR="$(mktemp)"; trap 'rm -f "$JAR"' EXIT
pass=0; fail=0
ok()  { echo "  PASS  $*"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $*"; fail=$((fail + 1)); }
c() { curl -sS -m 60 "${RES[@]}" -b "$JAR" -c "$JAR" "$@"; }
code() { c -o /dev/null -w '%{http_code}' "$@"; }

echo "== Acceso"
[[ "$(code "$PANEL/api/projects")" == 401 ]] && ok "sin sesión → 401" || bad "sin sesión no da 401"
[[ "$(code -X POST "$PANEL/api/login" -H 'Content-Type: application/json' -d '{"email":"x","password":"y"}')" == 403 ]] \
  && ok "login sin cabecera CSRF → 403" || bad "login sin CSRF aceptado"
[[ "$(code -X POST "$PANEL/api/login" -H 'x-mp-csrf: 1' -H "Origin: https://evil.example" -H 'Content-Type: application/json' -d '{}')" == 403 ]] \
  && ok "Origin ajeno → 403" || bad "Origin ajeno aceptado"
[[ "$(code -X POST "$PANEL/api/login" -H 'x-mp-csrf: 1' -H 'Content-Type: application/json' -d '{"email":"x@y.z","password":"mala"}')" == 401 ]] \
  && ok "contraseña incorrecta → 401" || bad "contraseña incorrecta no da 401"
[[ "$(code -X POST "$PANEL/api/login" -H 'x-mp-csrf: 1' -H 'Content-Type: application/json' \
  -d "{\"email\":\"$CONSOLE_ADMIN_EMAIL\",\"password\":\"$CONSOLE_ADMIN_PASSWORD\"}")" == 200 ]] && ok "login correcto" || bad "login correcto falló"

echo "== API del panel"
list="$(c "$PANEL/api/projects")"
[[ "$list" == *"\"slug\":\"$SLUG\""* ]] && ok "lista incluye $SLUG" || bad "lista: ${list:0:200}"
[[ "$(code "$PANEL/api/projects/$SLUG/keys")" == 200 ]] && ok "keys de $SLUG" || bad "keys"
[[ "$(code "$PANEL/api/projects/..%2F..%2Fetc/keys")" == 404 ]] && ok "ruta con ../ → 404" || bad "ruta con ../ no rechazada"
[[ "$(code -X POST "$PANEL/api/projects" -H 'x-mp-csrf: 1' -H 'Content-Type: application/json' -d '{"slug":"x; rm -rf /"}')" == 400 ]] \
  && ok "nombre con comando → 400" || bad "nombre con comando no rechazado"
[[ "$(code -X POST "$PANEL/api/projects" -H 'x-mp-csrf: 1' -H 'Content-Type: application/json' -d '{"slug":"panel"}')" == 400 ]] \
  && ok "nombre reservado → 400" || bad "nombre reservado aceptado"
[[ "$(code -X DELETE "$PANEL/api/projects/$SLUG" -H 'x-mp-csrf: 1' -H 'Content-Type: application/json' -d '{}')" == 400 ]] \
  && ok "borrar sin confirmar → 400" || bad "borrar sin confirmar aceptado"
[[ "$(code "$PANEL/api/exec")" == 404 ]] && ok "ruta desconocida → 404" || bad "ruta desconocida"

echo "== SSO"
authcode="$(c -X POST "$PANEL/api/projects/$SLUG/auth-code" -H 'x-mp-csrf: 1' | sed -nE 's/.*"code":"([^"]+)".*/\1/p')"
[[ -n "$authcode" ]] && ok "código SSO emitido" || bad "sin código SSO"
r="$(c -X POST "$PROJ/api/auth/admin/sessions/exchange" -H 'Content-Type: application/json' -d "{\"code\":\"$authcode\"}")"
tok="$(sed -nE 's/.*"accessToken":"([^"]+)".*/\1/p' <<<"$r")"
[[ -n "$tok" ]] && ok "el backend de $SLUG acepta el código → sesión admin" || bad "exchange: ${r:0:200}"
[[ -n "$tok" && "$(code "$PROJ/api/secrets" -H "Authorization: Bearer $tok")" == 200 ]] && ok "la sesión SSO opera como admin" || bad "sesión SSO sin permisos"
other="$(c "$PANEL/api/projects" | grep -oE '"slug":"[a-z0-9-]+"' | cut -d'"' -f4 | grep -vx "$SLUG" | head -1)"
if [[ -n "$other" ]]; then
  if [[ -n "${MP_DOMAIN:-}" ]]; then OP="https://$other.$MP_DOMAIN"; else OP="http://$other.localhost:$HTTP_PORT"; RES+=(--resolve "$other.localhost:$HTTP_PORT:127.0.0.1"); fi
  [[ "$(code -X POST "$OP/api/auth/admin/sessions/exchange" -H 'Content-Type: application/json' -d "{\"code\":\"$authcode\"}")" =~ ^40[13]$ ]] \
    && ok "el código de $SLUG no sirve en $other" || bad "el código de $SLUG abrió $other"
fi

echo "== Fuerza bruta"
for i in 1 2 3 4 5; do code -X POST "$PANEL/api/login" -H 'x-mp-csrf: 1' -H 'Content-Type: application/json' -d '{"email":"a@b.c","password":"x"}' >/dev/null; done
[[ "$(code -X POST "$PANEL/api/login" -H 'x-mp-csrf: 1' -H 'Content-Type: application/json' -d '{"email":"a@b.c","password":"x"}')" == 429 ]] \
  && ok "bloqueo tras 5 intentos fallidos → 429" || bad "sin bloqueo por fuerza bruta"
docker restart insforge-mp-console-1 >/dev/null && sleep 2   # clear the lockout for the next run

echo
echo "Resultado: $pass PASS, $fail FAIL"
[[ $fail -eq 0 ]]
