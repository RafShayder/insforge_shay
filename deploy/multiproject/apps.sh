# shellcheck shell=bash
# Web apps for insforge-mp (sourced by insforge-mp). Each app lives in
# $APPS_HOME/<name>, is owned by the unprivileged `insforge-apps` user and is
# published at https://<name>.web.<MP_DOMAIN> by the shared Caddy proxy.
#
#   static  built once (npm run build), Caddy serves the output folder
#   node    built once, then run by pm2 (as insforge-apps) on a private port
#           4001-4999; Caddy proxies to it. The port is not reachable from
#           the internet: the host firewall only lets Docker networks in.
#
# Layout:
#   $APPS_HOME/<name>/app.env           metadata (kind, port, project, …), no secrets
#   $APPS_HOME/<name>/shared/user.env   env vars set with `app env` (secret)
#   $APPS_HOME/<name>/shared/insforge.env  URL + anon key of the linked project
#   $APPS_HOME/<name>/releases/<ts>/    one folder per deploy (last 3 kept)
#   $APPS_HOME/<name>/current           -> releases/<ts> (switched atomically)
#   $APPS_HOME/<name>/logs/{out,err}.log
#
# Deploys come over SSH as a tar.gz on stdin (see deploy-app.sh), so whoever
# can deploy already has a shell on the server; the build and the app still
# run as insforge-apps, never as root or with Docker access.

APPS_HOME="${APPS_HOME:-/srv/insforge-apps}"
APPS_USER="insforge-apps"
APPS_USER_HOME="/var/lib/insforge-apps"
APP_PORT_MIN=4001
APP_PORT_MAX=4999
APP_MAX_UPLOAD=$((300 * 1024 * 1024))
APP_KEEP_RELEASES=3
# Export KEY=value lines literally (no shell expansion of values).
LOAD_ENV='{ while IFS= read -r l; do [[ -n "$l" ]] && export "$l"; done < ./.env.production.local; true; }'

asapp() {
  sudo -u "$APPS_USER" -H env PM2_HOME="$APPS_USER_HOME/.pm2" COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
    PATH="/usr/local/bin:/usr/bin:/bin" "$@"
}
need_app() {
  [[ "${1:-}" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || die "nombre de app inválido '${1:-}': minúsculas, números y guiones, 2-31 caracteres"
}
adir() { echo "$APPS_HOME/$1"; }
app_exists() { [[ -f "$(adir "$1")/app.env" ]]; }
aget() { envget "$(adir "$1")/app.env" "$2" 2>/dev/null || true; }
app_names() {
  [[ -d "$APPS_HOME" ]] || return 0
  find "$APPS_HOME" -mindepth 2 -maxdepth 2 -name app.env -printf '%h\n' 2>/dev/null | xargs -rn1 basename | sort
}
app_url() {
  if [[ -n "${MP_DOMAIN:-}" ]]; then echo "https://$1.web.$MP_DOMAIN"
  else echo "http://$1.web.localhost:${HTTP_PORT:-80}"; fi
}
apps_ready() {
  id "$APPS_USER" >/dev/null 2>&1 && [[ -d "$APPS_HOME" ]] && command -v node >/dev/null && command -v pm2 >/dev/null \
    || die "el servidor no está preparado para webs: corre 'sudo deploy/multiproject/apps-setup.sh'"
}

# Write a file as insforge-apps from stdin. mode: 600 or 644.
app_write() { asapp sh -c 'umask 077; cat > "$1.tmp" && chmod "$2" "$1.tmp" && mv -f "$1.tmp" "$1"' _ "$1" "$2"; }

aset() { # app key value
  local f; f="$(adir "$1")/app.env"
  { grep -vE "^$2=" "$f" 2>/dev/null || true; echo "$2=$3"; } | app_write "$f" 644
}

free_port() {
  local used p
  used=" $(for a in $(app_names); do aget "$a" PORT; done | tr '\n' ' ') "
  for ((p = APP_PORT_MIN; p <= APP_PORT_MAX; p++)); do
    [[ "$used" == *" $p "* ]] && continue
    ss -Hltn "sport = :$p" 2>/dev/null | grep -q . && continue
    echo "$p"; return 0
  done
  die "no quedan puertos libres"
}

# Merge insforge.env then user.env (user wins) into one env file.
merged_env() {
  local d; d="$(adir "$1")/shared"
  asapp sh -c 'cat "$1/insforge.env" "$1/user.env" 2>/dev/null || true' _ "$d" \
    | { grep -E '^[A-Za-z_][A-Za-z0-9_]*=' || true; } \
    | sed -E "s/^([^=]+)=([\"'])(.*)\\2$/\\1=\\3/" \
    | awk -F= '{k=$1} {v[k]=$0; if(!(k in seen)){o[++n]=k; seen[k]=1}} END{for(i=1;i<=n;i++) print v[o[i]]}'
}

link_project() { # app slug server_key(0/1)
  local a="$1" s="$2" withkey="${3:-0}" url anon key
  exists "$s" || die "no existe el proyecto InsForge '$s'"
  url="$(penv "$s" API_BASE_URL)"; anon="$(penv "$s" ACCESS_ANON_KEY)"; key="$(penv "$s" ACCESS_API_KEY)"
  {
    echo "# Proyecto InsForge '$s' (lo escribe insforge-mp; no editar)"
    local p
    for p in "" VITE_ NEXT_PUBLIC_ PUBLIC_ REACT_APP_ EXPO_PUBLIC_; do
      echo "${p}INSFORGE_URL=$url"
      echo "${p}INSFORGE_BASE_URL=$url"
      echo "${p}INSFORGE_ANON_KEY=$anon"
    done
    if [[ "$withkey" == 1 ]]; then echo "INSFORGE_API_KEY=$key"; fi
  } | app_write "$(adir "$a")/shared/insforge.env" 600
  aset "$a" PROJECT "$s"
  aset "$a" SERVER_KEY "$withkey"
}

write_ecosystem() { # app
  local a="$1" d; d="$(adir "$1")"
  merged_env "$a" | asapp node -e '
    const fs = require("fs");
    const [dir, name, port, start, mem] = process.argv.slice(1);
    const env = { NODE_ENV: "production" };
    for (const line of fs.readFileSync(0, "utf8").split("\n")) {
      const i = line.indexOf("=");
      if (i > 0) env[line.slice(0, i)] = line.slice(i + 1).replace(/^(["\x27])(.*)\1$/, "$2");
    }
    Object.assign(env, { PORT: port, HOST: "0.0.0.0", HOSTNAME: "0.0.0.0" });
    const app = {
      name: "web-" + name, cwd: dir + "/current", script: "/bin/bash", args: ["-c", start],
      interpreter: "none", env, max_memory_restart: mem, autorestart: true,
      restart_delay: 2000, max_restarts: 20, min_uptime: 5000, kill_timeout: 8000,
      out_file: dir + "/logs/out.log", error_file: dir + "/logs/err.log", merge_logs: true, time: true,
    };
    fs.writeFileSync(dir + "/ecosystem.json.tmp", JSON.stringify({ apps: [app] }, null, 2), { mode: 0o600 });
    fs.renameSync(dir + "/ecosystem.json.tmp", dir + "/ecosystem.json");
  ' "$d" "$a" "$(aget "$a" PORT)" "$(aget "$a" START)" "$(aget "$a" MEMORY)"
}

node_healthy() { # port seconds
  local i code
  for ((i = 0; i < $2; i++)); do
    code="$(curl -s -o /dev/null -m 3 -w '%{http_code}' "http://127.0.0.1:$1/" || true)"
    [[ "$code" != 000 ]] && return 0
    sleep 1
  done
  return 1
}

pm2_reload() { # app
  write_ecosystem "$1"
  asapp pm2 startOrReload "$(adir "$1")/ecosystem.json" --update-env >/dev/null
  asapp pm2 save --force >/dev/null
}

pm2_status() { # name -> online|stopped|errored|…|none
  asapp pm2 jlist 2>/dev/null | node -e '
    let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => {
      let st = "none";
      try { const p = JSON.parse(s).find((x) => x.name === process.argv[1]); if (p) st = p.pm2_env.status; } catch {}
      console.log(st);
    });' "web-$1"
}

set_current() { # app release-id
  asapp ln -sfn "releases/$2" "$(adir "$1")/current.new"
  asapp mv -Tf "$(adir "$1")/current.new" "$(adir "$1")/current"
}

current_release() { basename "$(readlink "$(adir "$1")/current" 2>/dev/null)" 2>/dev/null || true; }

releases() { asapp find "$(adir "$1")/releases" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort; }

# ----------------------------------------------------------------- commands

app_usage() {
  cat <<'EOF'
insforge-mp app deploy <nombre> [opciones] < codigo.tar.gz
    --kind static|node   obligatorio la primera vez (luego se recuerda)
    --project <slug>     inyecta URL y anon key del proyecto InsForge en el .env
    --server-key         añade también INSFORGE_API_KEY (solo apps node, nunca en el navegador)
    --out <carpeta>      static: carpeta a servir (por defecto dist, build, out o .)
    --start "<comando>"  node: comando de arranque (por defecto "npm start")
    --build "<comando>"  comando de build (por defecto "npm run build" si existe)
    --no-build           no compilar (código ya compilado)
    --no-spa             static: no redirigir rutas desconocidas a index.html
    --memory 512M        node: pm2 reinicia la app si pasa de esto
    --force              reemplazar una web que pertenece a otro proyecto
insforge-mp app list
insforge-mp app info|logs|restart|stop|start|rollback <nombre>
insforge-mp app env <nombre> [set K=V ...|unset K ...]
insforge-mp app remove <nombre>
EOF
}

cmd_app() {
  local sub="${1:-}"; shift || true
  load_core
  case "$sub" in
    deploy)   app_deploy "$@" ;;
    list|ls)  app_list ;;
    info)     app_info "${1:-}" ;;
    logs)     app_logs "${1:-}" "${2:-200}" ;;
    restart|start) app_restart "${1:-}" ;;
    stop)     app_stop "${1:-}" ;;
    rollback) app_rollback "${1:-}" ;;
    env)      app_env "$@" ;;
    remove|rm) app_remove "${1:-}" ;;
    process-requests) app_process_requests ;;
    *) app_usage; exit 1 ;;
  esac
}

app_deploy() {
  local a="${1:-}"; shift || true
  need_app "$a"; apps_ready
  local kind="" project="" out="" start="" build="" nobuild=0 spa="" mem="" serverkey="" force=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --kind) kind="${2:-}"; shift 2 ;;
      --project) project="${2:-}"; shift 2 ;;
      --server-key) serverkey=1; shift ;;
      --out) out="${2:-}"; shift 2 ;;
      --start) start="${2:-}"; shift 2 ;;
      --build) build="${2:-}"; shift 2 ;;
      --no-build) nobuild=1; shift ;;
      --no-spa) spa=0; shift ;;
      --memory) mem="${2:-}"; shift 2 ;;
      --force) force=1; shift ;;
      *) die "opción desconocida: $1" ;;
    esac
  done
  [[ -t 0 ]] && die "envía el código por stdin (usa deploy-app.sh desde tu equipo)"

  exec 9>"/tmp/insforge-app-$a.lock"
  flock -n 9 || die "ya hay un deploy en curso para '$a'"

  local d; d="$(adir "$a")"
  local first=0
  # Never let a deploy for one project silently replace another project's web.
  if app_exists "$a" && [[ -n "$project" && -n "$(aget "$a" PROJECT)" && "$project" != "$(aget "$a" PROJECT)" && $force == 0 ]]; then
    die "la web '$a' ya existe y es del proyecto '$(aget "$a" PROJECT)'. Usa otro nombre, o --force para reemplazarla"
  fi
  if ! app_exists "$a"; then
    [[ "$kind" == static || "$kind" == node ]] || die "primer deploy de '$a': indica --kind static o --kind node"
    first=1
    asapp mkdir -p "$d/releases" "$d/logs" "$d/shared"
    asapp chmod 755 "$d" "$d/releases" "$d/logs"; asapp chmod 700 "$d/shared"
    asapp touch "$d/shared/user.env"; asapp chmod 600 "$d/shared/user.env"
    printf 'NAME=%s\nKIND=%s\nCREATED=%s\n' "$a" "$kind" "$(date -Iseconds)" | app_write "$d/app.env" 644
    [[ "$kind" == node ]] && aset "$a" PORT "$(free_port)"
  fi
  if [[ -n "$kind" && "$kind" != "$(aget "$a" KIND)" ]]; then
    [[ "$kind" == static || "$kind" == node ]] || die "--kind debe ser static o node"
    [[ "$(aget "$a" KIND)" == node ]] && { asapp pm2 delete "web-$a" >/dev/null 2>&1 || true; asapp pm2 save --force >/dev/null; }
    aset "$a" KIND "$kind"
    [[ "$kind" == node && -z "$(aget "$a" PORT)" ]] && aset "$a" PORT "$(free_port)"
  fi
  kind="$(aget "$a" KIND)"
  [[ -n "$out" ]] && { [[ "$out" =~ ^[A-Za-z0-9._/-]+$ && "$out" != *..* && "$out" != /* ]] || die "--out inválido"; aset "$a" OUT "$out"; }
  [[ -n "$start" ]] && aset "$a" START "$start"
  [[ -z "$(aget "$a" START)" ]] && aset "$a" START "npm start"
  [[ -n "$build" ]] && aset "$a" BUILD "$build"
  [[ -n "$spa" ]] && aset "$a" SPA "$spa"
  [[ -z "$(aget "$a" SPA)" ]] && aset "$a" SPA 1
  [[ -n "$mem" ]] && { [[ "$mem" =~ ^[0-9]+[MG]$ ]] || die "--memory inválido (ej. 512M)"; aset "$a" MEMORY "$mem"; }
  [[ -z "$(aget "$a" MEMORY)" ]] && aset "$a" MEMORY 512M
  [[ -n "$project" ]] && link_project "$a" "$project" "${serverkey:-$(aget "$a" SERVER_KEY)}"
  [[ -z "$project" && -n "$serverkey" && -n "$(aget "$a" PROJECT)" ]] && link_project "$a" "$(aget "$a" PROJECT)" 1
  # Refresh project values on every deploy (keys may have been rotated).
  [[ -z "$project" && -z "$serverkey" && -n "$(aget "$a" PROJECT)" ]] && exists "$(aget "$a" PROJECT)" \
    && link_project "$a" "$(aget "$a" PROJECT)" "$(aget "$a" SERVER_KEY)"

  # 1. receive
  local rel; rel="$(date +%Y%m%d-%H%M%S)"
  local r="$d/releases/$rel"
  echo "→ recibiendo código ($a, $kind)"
  asapp mkdir -p "$r"
  APP_TMP="$(mktemp)"; APP_NAME="$a"; APP_PARTIAL="$r"; APP_PREV="$(current_release "$a")"; APP_SWITCHED=0
  # If the client disconnects or the deploy is killed half-way, leave no
  # half-built release behind and keep the previous version online.
  trap app_abort EXIT
  trap 'exit 130' HUP INT TERM PIPE
  head -c $((APP_MAX_UPLOAD + 1)) > "$APP_TMP"
  [[ $(stat -c %s "$APP_TMP") -le $APP_MAX_UPLOAD ]] || { asapp rm -rf "$r"; die "el paquete pasa de $((APP_MAX_UPLOAD / 1048576)) MB"; }
  asapp tar -xzf - -C "$r" --no-same-owner --no-same-permissions < "$APP_TMP" \
    || { asapp rm -rf "$r"; die "no pude descomprimir el paquete (¿es tar.gz?)"; }
  rm -f "$APP_TMP"
  # deploy-app.sh --env-file: variables travel inside the package (never on a
  # command line); they are saved in shared/user.env before the build.
  if [[ -f "$r/.insforge-deploy.env" ]]; then
    local cur new
    cur="$(asapp cat "$d/shared/user.env")"
    new="$(asapp cat "$r/.insforge-deploy.env" | tr -d '\r' | grep -E '^[A-Za-z_][A-Za-z0-9_]*=' || true)"
    asapp rm -f "$r/.insforge-deploy.env"
    local k n=0
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      k="${line%%=*}"
      cur="$(printf '%s\n' "$cur" | grep -vE "^$k=" || true)"$'\n'"$line"; n=$((n + 1))
    done <<< "$new"
    printf '%s\n' "$cur" | sed '/^$/d' | app_write "$d/shared/user.env" 600
    echo "→ $n variable(s) guardadas desde --env-file"
  fi
  # Vite, Next, CRA and Astro read this file at build time.
  merged_env "$a" | app_write "$r/.env.production.local" 600

  # 2. install + build (as insforge-apps, with the app's env exported)
  if [[ -f "$r/package.json" && "$nobuild" == 0 ]]; then
    local pm="npm"
    [[ -f "$r/pnpm-lock.yaml" ]] && pm="pnpm"
    [[ -f "$r/yarn.lock" ]] && pm="yarn"
    local install
    case "$pm" in
      pnpm) install="corepack pnpm install --frozen-lockfile" ;;
      yarn) install="corepack yarn install --frozen-lockfile" ;;
      *) if [[ -f "$r/package-lock.json" ]]; then install="npm ci --no-audit --no-fund"; else install="npm install --no-audit --no-fund"; fi ;;
    esac
    local bcmd; bcmd="$(aget "$a" BUILD)"
    if [[ -z "$bcmd" ]] && node -e 'process.exit(require(process.argv[1]).scripts?.build?0:1)' "$r/package.json" 2>/dev/null; then
      bcmd="$pm run build"
    fi
    echo "→ instalando dependencias ($install)"
    asapp bash -c 'cd "$1" && '"$LOAD_ENV"' && timeout 900 '"$install"' 2>&1 | tail -n 25; exit ${PIPESTATUS[0]}' _ "$r" \
      || { asapp rm -rf "$r"; die "falló la instalación de dependencias"; }
    if [[ -n "$bcmd" ]]; then
      echo "→ compilando ($bcmd)"
      asapp bash -c 'cd "$1" && '"$LOAD_ENV"' && NODE_ENV=production timeout 1200 bash -c "$2" 2>&1 | tail -n 40; exit ${PIPESTATUS[0]}' _ "$r" "$bcmd" \
        || { asapp rm -rf "$r"; die "falló el build"; }
    fi
  fi

  # 3. static: find the folder to serve
  if [[ "$kind" == static ]]; then
    local o; o="$(aget "$a" OUT)"
    if [[ -z "$o" ]]; then
      for o in dist build out public .; do [[ -f "$r/$o/index.html" ]] && break; done
    fi
    [[ -f "$r/$o/index.html" ]] || { asapp rm -rf "$r"; die "no encuentro index.html en '$o' (usa --out)"; }
    aset "$a" SERVE "$o"
  fi

  # 4. switch
  local prev; prev="$(current_release "$a")"
  set_current "$a" "$rel"; APP_SWITCHED=1
  if [[ "$kind" == node ]]; then
    echo "→ arrancando con pm2 en el puerto $(aget "$a" PORT)"
    pm2_reload "$a"
    if ! node_healthy "$(aget "$a" PORT)" 90; then
      echo "La app no respondió en el puerto $(aget "$a" PORT). Últimos logs:" >&2
      tail -n 30 "$d/logs/err.log" "$d/logs/out.log" >&2 2>/dev/null || true
      if [[ -n "$prev" ]]; then
        set_current "$a" "$prev"; pm2_reload "$a"; asapp rm -rf "$r"; APP_PARTIAL=""
        die "deploy revertido a $prev. Revisa que la app escuche en process.env.PORT"
      fi
      die "revisa que la app escuche en process.env.PORT (y en 0.0.0.0)"
    fi
  fi
  aset "$a" RELEASE "$rel"
  aset "$a" DEPLOYED "$(date -Iseconds)"
  APP_PARTIAL=""

  # 5. proxy + cleanup
  cmd_proxy >/dev/null
  local old; old="$(releases "$a" | head -n -"$APP_KEEP_RELEASES")"
  for x in $old; do [[ "$x" != "$rel" ]] && asapp rm -rf "$d/releases/$x"; done
  echo
  echo "Publicada: $(app_url "$a")"
  [[ $first == 1 && -n "${MP_DOMAIN:-}" ]] && echo "(la primera visita puede tardar unos segundos mientras se emite el certificado HTTPS)"
  return 0
}

app_abort() {
  local rc=$?
  rm -f "${APP_TMP:-}"
  if [[ -n "${APP_PARTIAL:-}" ]]; then
    if [[ "${APP_SWITCHED:-0}" == 1 && -n "${APP_PREV:-}" ]]; then
      set_current "$APP_NAME" "$APP_PREV" || true
      [[ "$(aget "$APP_NAME" KIND)" == node ]] && { pm2_reload "$APP_NAME" || true; }
    fi
    asapp rm -rf "$APP_PARTIAL" || true
  fi
  exit $rc
}

app_list() {
  printf '%-20s %-7s %-6s %-14s %-9s %-46s %s\n' APP TIPO PUERTO PROYECTO ESTADO URL DEPLOY
  local a st
  for a in $(app_names); do
    if [[ "$(aget "$a" KIND)" == node ]]; then st="$(pm2_status "$a")"
    elif [[ -n "$(current_release "$a")" ]]; then st=online; else st=vacía; fi
    printf '%-20s %-7s %-6s %-14s %-9s %-46s %s\n' "$a" "$(aget "$a" KIND)" "$(aget "$a" PORT)" \
      "$(aget "$a" PROJECT)" "$st" "$(app_url "$a")" "$(aget "$a" DEPLOYED | cut -c1-16)"
  done
}

app_info() {
  local a="$1"; need_app "$a"; app_exists "$a" || die "no existe la app '$a'"
  echo "URL:       $(app_url "$a")"
  sed 's/^/           /' "$(adir "$a")/app.env"
  echo "Releases:  $(releases "$a" | tr '\n' ' ')"
  echo "Actual:    $(current_release "$a")"
  [[ "$(aget "$a" KIND)" == node ]] && echo "pm2:       $(pm2_status "$a")"
  return 0
}

app_logs() {
  local a="$1"; need_app "$a"; app_exists "$a" || die "no existe la app '$a'"
  [[ "$(aget "$a" KIND)" == node ]] || die "'$a' es estática: no tiene logs de proceso"
  [[ "$2" =~ ^[0-9]+$ ]] || die "líneas inválidas"
  tail -n "$2" "$(adir "$a")/logs/out.log" "$(adir "$a")/logs/err.log" 2>/dev/null || true
}

app_restart() {
  local a="$1"; need_app "$a"; app_exists "$a" || die "no existe la app '$a'"; apps_ready
  [[ "$(aget "$a" KIND)" == node ]] || { echo "'$a' es estática: no hay proceso que reiniciar"; return 0; }
  [[ -n "$(aget "$a" PROJECT)" ]] && exists "$(aget "$a" PROJECT)" && link_project "$a" "$(aget "$a" PROJECT)" "$(aget "$a" SERVER_KEY)"
  local r; r="$(adir "$a")/current"
  merged_env "$a" | app_write "$r/.env.production.local" 600
  pm2_reload "$a"
  node_healthy "$(aget "$a" PORT)" 60 && echo "'$a' reiniciada" || die "no responde; mira: insforge-mp app logs $a"
}

app_stop() {
  local a="$1"; need_app "$a"; app_exists "$a" || die "no existe la app '$a'"
  [[ "$(aget "$a" KIND)" == node ]] || die "'$a' es estática; para quitarla usa 'app remove'"
  asapp pm2 stop "web-$a" >/dev/null; asapp pm2 save --force >/dev/null; echo "'$a' detenida"
}

app_rollback() {
  local a="$1"; need_app "$a"; app_exists "$a" || die "no existe la app '$a'"
  local cur prev; cur="$(current_release "$a")"
  prev="$(releases "$a" | grep -v "^$cur$" | awk -v c="$cur" '$0 < c' | tail -1)"
  [[ -n "$prev" ]] || die "no hay un release anterior"
  set_current "$a" "$prev"
  [[ "$(aget "$a" KIND)" == node ]] && pm2_reload "$a"
  aset "$a" RELEASE "$prev"
  echo "'$a' volvió a $prev"
}

app_env() {
  local a="${1:-}"; shift || true
  need_app "$a"; app_exists "$a" || die "no existe la app '$a'"
  local f; f="$(adir "$a")/shared/user.env"
  local op="${1:-}"; shift || true
  case "$op" in
    "")
      echo "# Variables propias (shared/user.env):"
      asapp cat "$f" | sed -E 's/=(.{0,4}).*/=\1…/'
      if [[ -n "$(aget "$a" PROJECT)" ]]; then echo "# + URL y anon key del proyecto '$(aget "$a" PROJECT)'"; fi
      ;;
    set|unset)
      local cur; cur="$(asapp cat "$f")"
      local kv k
      for kv in "$@"; do
        k="${kv%%=*}"
        [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "nombre de variable inválido: $k"
        [[ "$op" == set && "$kv" != *=* ]] && die "usa KEY=valor"
        cur="$(printf '%s\n' "$cur" | grep -vE "^$k=" || true)"
        [[ "$op" == set ]] && cur="$cur"$'\n'"$kv"
      done
      printf '%s\n' "$cur" | sed '/^$/d' | app_write "$f" 600
      echo "Guardado. Se aplica en el próximo deploy$([[ "$(aget "$a" KIND)" == node ]] && echo " o con: insforge-mp app restart $a")."
      ;;
    *) die "uso: insforge-mp app env <nombre> [set K=V ...|unset K ...]" ;;
  esac
}

app_remove() {
  local a="$1"; need_app "$a"; app_exists "$a" || die "no existe la app '$a'"
  confirm "$a" "Esto BORRA la web '$a' y su código del servidor."
  [[ "$(aget "$a" KIND)" == node ]] && { asapp pm2 delete "web-$a" >/dev/null 2>&1 || true; asapp pm2 save --force >/dev/null; }
  asapp rm -rf "$(adir "$a")"
  cmd_proxy >/dev/null
  echo "Web '$a' eliminada."
}

# Requests from the web panel. The panel's agent has no rights over pm2 or
# $APPS_HOME, so it drops "<action> <name>" into $MP_HOME/app-requests/<id>.req
# and a systemd path unit (insforge-mp-apps.path) runs this as the admin user.
# Only these actions and valid names are accepted; results go to app-results/.
app_process_requests() {
  local qd="$MP_HOME/app-requests" rd="$MP_HOME/app-results" f id action name out rc
  mkdir -p "$qd" "$rd"
  for f in "$qd"/*; do
    [[ -e "$f" ]] || continue
    id="$(basename "$f" .req)"
    if [[ "$f" != *.req || ! "$id" =~ ^[a-f0-9]{32}$ ]]; then rm -f "$f"; continue; fi
    action=""; name=""
    read -r action name _ < "$f" || true
    rm -f "$f"
    if [[ ! "$action" =~ ^(remove|restart|stop)$ || ! "$name" =~ ^[a-z][a-z0-9-]{1,30}$ ]]; then
      out="solicitud inválida"; rc=2
    else
      set +e
      out="$(MP_ASSUME_YES=1 "$MPDIR/insforge-mp" app "$action" "$name" 2>&1)"; rc=$?
      set -e
    fi
    echo "$(date -Iseconds) panel: $action $name -> $rc" >> "$MP_HOME/app-requests.log"
    node -e 'process.stdout.write(JSON.stringify({ ok: process.argv[1] === "0", output: process.argv[2].slice(-4000) }))' \
      "$rc" "$out" > "$rd/$id.json.tmp" && mv -f "$rd/$id.json.tmp" "$rd/$id.json"
  done
  find "$rd" -type f -mmin +60 -delete 2>/dev/null || true
}

# Caddy blocks for every app (called from write_caddyfile).
write_app_blocks() {
  local a host kind
  for a in $(app_names); do
    [[ -n "$(current_release "$a")" ]] || continue
    kind="$(aget "$a" KIND)"
    if [[ -n "${MP_DOMAIN:-}" ]]; then host="$a.web.$MP_DOMAIN"; else host="http://$a.web.localhost:${HTTP_PORT:-80}"; fi
    echo "$host {"
    echo "  encode zstd gzip"
    if [[ "$kind" == node ]]; then
      echo "  reverse_proxy host.docker.internal:$(aget "$a" PORT)"
    else
      local serve; serve="$(aget "$a" SERVE)"; [[ "$serve" == . ]] && serve=""
      echo "  root * $(adir "$a")/current${serve:+/$serve}"
      echo "  @assets path /assets/* /_next/static/* /_astro/* /static/*"
      echo "  header @assets Cache-Control \"public, max-age=31536000, immutable\""
      # route keeps this order: hidden files are refused before try_files.
      echo "  route {"
      echo "    @hidden path_regexp /\\.(env|git)"
      echo "    respond @hidden 404"
      if [[ "$(aget "$a" SPA)" != 0 ]]; then echo "    try_files {path} {path}/ /index.html"; fi
      echo "    file_server"
      echo "  }"
    fi
    echo "}"
  done
}
