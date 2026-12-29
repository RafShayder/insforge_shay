#!/usr/bin/env bash
# insforge: one local command for AI agents (and people) to work with an
# insforge-mp server over SSH. Works in Linux, macOS, WSL and Git Bash.
#
#   insforge list                                   projects
#   insforge new <slug>                             create a project
#   insforge keys <slug>                            URL, admin login, API key, anon key
#   insforge link <slug> [carpeta]                  link the InsForge CLI to the project (one step)
#   insforge deploy <nombre> [carpeta] [opciones]   publish a web at https://<nombre>.web.<dominio>
#       --kind static|node  --project <slug>  --env-file <archivo>  --prebuilt <carpeta>
#       --server-key  --out <dir>  --start "<cmd>"  --build "<cmd>"  --no-build  --no-spa  --memory 512M  --force
#   insforge app list|info|logs|env|restart|start|stop|rollback ...
#   insforge backup <slug>
#
# Settings (environment, optional):
#   INSFORGE_SERVER   user@host                (default below)
#   INSFORGE_SSH_KEY  private key              (default ~/.ssh/insforge-agents)
#
# The server only accepts the commands above from the agents' key (forced
# command `insforge-mp gateway`): no shell, no scp, no deleting.
set -euo pipefail
INSFORGE_SERVER="${INSFORGE_SERVER:-ubuntu@144.22.52.87}"
INSFORGE_SSH_KEY="${INSFORGE_SSH_KEY:-$HOME/.ssh/insforge-agents}"
die() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-1}"; }

ssh_opts=(-o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=30 -o StrictHostKeyChecking=accept-new)
[[ -f "$INSFORGE_SSH_KEY" ]] && ssh_opts+=(-i "$INSFORGE_SSH_KEY" -o IdentitiesOnly=yes)

# Run `insforge-mp <args...>` remotely; args travel base64-encoded (no remote shell parsing).
remote() {
  local b64
  b64="$(printf '%s\0' "$@" | base64 | tr -d '\n\r')"
  ssh "${ssh_opts[@]}" "$INSFORGE_SERVER" "insforge-mp gw $b64"
}

cmd_link() {
  local slug="${1:-}" dir="${2:-.}" out url key
  [[ "$slug" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || die "uso: insforge link <slug> [carpeta]"
  out="$(remote keys "$slug" </dev/null)"
  url="$(printf '%s\n' "$out" | awk '/^URL:/{print $2}')"
  key="$(printf '%s\n' "$out" | awk '/^API key:/{print $3}')"
  [[ -n "$url" && -n "$key" ]] || die "no pude leer las keys de '$slug'"
  cd "$dir"
  npx -y @insforge/cli link --api-base-url "$url" --api-key "$key" -y >/dev/null
  if [[ -f .gitignore ]] && ! grep -qxE '\.insforge/?' .gitignore; then echo ".insforge/" >> .gitignore; fi
  printf '%s\n' "$out" | grep -E '^(URL|Anon key):'
  echo "CLI enlazado a $slug en $(pwd) (la API key quedó en .insforge/, que no se sube ni se versiona)."
}

cmd_deploy() {
  local name="${1:-}"; shift || true
  [[ "$name" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || die "uso: insforge deploy <nombre> [carpeta] [opciones]"
  local dir="." prebuilt="" envfile="" args=()
  if [[ $# -gt 0 && "$1" != --* ]]; then dir="$1"; shift; fi
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --prebuilt) prebuilt="${2:-}"; shift 2 ;;
      --env-file) envfile="${2:-}"; shift 2 ;;
      *) args+=("$1"); shift ;;
    esac
  done
  local src excludes
  if [[ -n "$prebuilt" ]]; then
    [[ -f "$prebuilt/index.html" ]] || die "'$prebuilt' no tiene index.html"
    src="$prebuilt"; args+=(--no-build --out .)
    excludes=(--exclude=.env --exclude='.env.*' --exclude=.git)
  else
    [[ -d "$dir" ]] || die "no existe la carpeta '$dir'"
    src="$dir"
    excludes=(
      --exclude=node_modules --exclude=.git --exclude=.env --exclude='.env.*' --exclude=.insforge
      --exclude=.next --exclude=.nuxt --exclude=.svelte-kit --exclude=.turbo --exclude=.vercel
      --exclude=.output --exclude=.cache --exclude=coverage --exclude='*.log'
      --exclude=./dist --exclude=./build --exclude=./out --exclude=./.insforge-deploy.env
    )
  fi
  local extra=()
  if [[ -n "$envfile" ]]; then
    [[ -f "$envfile" ]] || die "no existe '$envfile'"
    ENV_TMPD="$(mktemp -d)"; trap 'rm -rf "${ENV_TMPD:-}"' EXIT; local tmpd="$ENV_TMPD"
    # Only KEY=value lines; never the admin key unless asked for by name.
    grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$envfile" | tr -d '\r' > "$tmpd/.insforge-deploy.env" || true
    extra=(-C "$tmpd" .insforge-deploy.env)
  fi
  echo "→ subiendo '$src' a $INSFORGE_SERVER como '$name'"
  # shellcheck disable=SC2068
  COPYFILE_DISABLE=1 tar -czf - "${excludes[@]}" -C "$src" . ${extra[@]+"${extra[@]}"} | remote app deploy "$name" ${args[@]+"${args[@]}"}
}

case "${1:-}" in
  ""|-h|--help|help) usage 0 ;;
  link)   shift; cmd_link "$@" ;;
  deploy) shift; cmd_deploy "$@" ;;
  *)      remote "$@" </dev/null ;;
esac
