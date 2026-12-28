#!/usr/bin/env bash
# Isolation checks between two running projects, through the public proxy.
#   deploy/multiproject/test-isolation.sh <slugA> <slugB>
# Creates a table, a secret, a function and an auth user in each project and
# checks that neither can see or use the other's. Leaves the test objects.
set -uo pipefail
A="${1:?slug A}"; B="${2:?slug B}"
MP_HOME="${MP_HOME:-$HOME/insforge-mp}"
penv() { grep -E "^$2=" "$MP_HOME/projects/$1/.env" | cut -d= -f2-; }
pass=0; fail=0
ok()  { echo "  PASS  $*"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $*"; fail=$((fail + 1)); }

# curl to a project's public URL; locally *.localhost resolves to 127.0.0.1.
call() { # slug method path [json] [extra curl args...]
  local s="$1" m="$2" p="$3" d="${4:-}"; shift 4 2>/dev/null || shift 3
  local url; url="$(penv "$s" API_BASE_URL)"
  local host; host="$(sed -E 's#https?://([^/:]+).*#\1#' <<<"$url")"
  local args=(-sS -m 30 -X "$m" "$url$p" -H 'Content-Type: application/json')
  [[ "$url" == http://*.localhost:* ]] && args+=(--resolve "$host:$(sed -E 's#.*:([0-9]+)$#\1#' <<<"$url"):127.0.0.1")
  [[ -n "$d" ]] && args+=(-d "$d")
  curl "${args[@]}" "$@"
}
admin() { local s="$1"; shift; call "$s" "$@" -H "x-api-key: $(penv "$s" ACCESS_API_KEY)"; }
anon()  { local s="$1"; shift; call "$s" "$@" -H "Authorization: Bearer $(penv "$s" ACCESS_ANON_KEY)"; }

echo "== Base de datos: misma tabla en los dos proyectos"
for s in "$A" "$B"; do
  admin "$s" POST /api/database/advance/rawsql \
    "{\"query\":\"CREATE TABLE IF NOT EXISTS public.mp_notes(id serial primary key, body text); GRANT SELECT ON public.mp_notes TO anon; INSERT INTO public.mp_notes(body) VALUES ('soy $s'); NOTIFY pgrst, 'reload schema';\"}" >/dev/null
done
sleep 2
ra="$(anon "$A" GET '/api/database/records/mp_notes?select=body')"
rb="$(anon "$B" GET '/api/database/records/mp_notes?select=body')"
[[ "$ra" == *"soy $A"* && "$ra" != *"soy $B"* ]] && ok "$A solo ve sus filas" || bad "$A ve: $ra"
[[ "$rb" == *"soy $B"* && "$rb" != *"soy $A"* ]] && ok "$B solo ve sus filas" || bad "$B ve: $rb"

echo "== Keys cruzadas"
code="$(call "$B" GET /api/secrets '' -o /dev/null -w '%{http_code}' -H "x-api-key: $(penv "$A" ACCESS_API_KEY)")"
[[ "$code" == 401 || "$code" == 403 ]] && ok "API key de $A rechazada en $B ($code)" || bad "API key de $A en $B → $code"
code="$(call "$B" GET '/api/database/records/mp_notes' '' -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(penv "$A" ACCESS_ANON_KEY)")"
[[ "$code" == 401 || "$code" == 403 ]] && ok "anon key de $A rechazada en $B ($code)" || bad "anon key de $A en $B → $code"

echo "== Auth: mismo email en los dos, usuarios independientes"
email="mp-test-$RANDOM@example.com"
for s in "$A" "$B"; do
  r="$(anon "$s" POST /api/auth/users "{\"email\":\"$email\",\"password\":\"Test-pass-123456\",\"name\":\"$s\"}")"
  [[ "$r" == *accessToken* || "$r" == *requireEmailVerification* || "$r" == *"\"user\""* ]] && ok "registro en $s" || bad "registro en $s: $r"
done
tokA="$(anon "$A" POST /api/auth/sessions "{\"email\":\"$email\",\"password\":\"Test-pass-123456\"}" | sed -nE 's/.*"accessToken":"([^"]+)".*/\1/p')"
if [[ -n "$tokA" ]]; then
  code="$(call "$B" GET /api/auth/sessions/current '' -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tokA")"
  [[ "$code" == 401 || "$code" == 403 ]] && ok "JWT de usuario de $A rechazado en $B ($code)" || bad "JWT de $A en $B → $code"
else
  echo "  SKIP  login (¿verificación de email activa?)"
fi

echo "== Secretos + funciones en el Deno compartido"
fn='module.exports = async function () { return new Response(JSON.stringify({ greeting: Deno.env.get(\"MP_GREETING\") }), { headers: { \"Content-Type\": \"application/json\" } }); }'
for s in "$A" "$B"; do
  admin "$s" POST /api/secrets "{\"key\":\"MP_GREETING\",\"value\":\"hola desde $s\"}" >/dev/null
  admin "$s" POST /api/functions "{\"name\":\"mp-hello\",\"slug\":\"mp-hello\",\"code\":\"$fn\",\"status\":\"active\"}" >/dev/null
done
fa="$(call "$A" GET /functions/mp-hello)"; fb="$(call "$B" GET /functions/mp-hello)"
[[ "$fa" == *"hola desde $A"* ]] && ok "función de $A usa su secreto" || bad "función de $A → $fa"
[[ "$fb" == *"hola desde $B"* ]] && ok "función de $B usa su secreto" || bad "función de $B → $fb"

echo "== Deno: token incorrecto o ausente"
dbA="$(penv "$A" DB_NAME)"
r="$(docker exec "insforge-$A-$A-api-1" node -e "fetch('http://deno:7133/t/$dbA.wrongtoken-wrongtoken/mp-hello').then(r=>console.log(r.status))")"
[[ "$r" == 404 ]] && ok "token incorrecto → 404" || bad "token incorrecto → $r"
r="$(docker exec "insforge-$A-$A-api-1" node -e "fetch('http://deno:7133/mp-hello').then(r=>console.log(r.status))")"
[[ "$r" == 404 ]] && ok "ruta sin proyecto → 404" || bad "ruta sin proyecto → $r"

echo
echo "Resultado: $pass PASS, $fail FAIL"
[[ $fail -eq 0 ]]
