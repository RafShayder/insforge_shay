#!/usr/bin/env bash
# Deploy a web app from this machine to an insforge-mp server, over SSH.
# Works in Linux, macOS, WSL and Git Bash (Windows).
#
#   deploy-app.sh <nombre> [carpeta] [opciones de 'insforge-mp app deploy']
#   deploy-app.sh <nombre> --prebuilt dist [--project <slug>]   # sube solo la carpeta ya compilada
#
# Examples:
#   deploy-app.sh tienda ./tienda --kind static --project tienda    # Vite/React: compila en el servidor
#   deploy-app.sh api-tienda . --kind node --project tienda --server-key
#   deploy-app.sh landing --prebuilt ./dist --kind static
#
# Settings (environment):
#   INSFORGE_SERVER   user@host of the server (required)
#   INSFORGE_SSH_KEY  private key file (optional)
#
# Never uploaded: node_modules, .git, .env*, .insforge (has the admin API key),
# build output folders (the server builds). Use `insforge-mp app env` on the
# server for extra env vars; --project injects the InsForge URL and anon key.
set -euo pipefail
die() { echo "error: $*" >&2; exit 1; }

name="${1:-}"; shift || true
[[ "$name" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || die "uso: deploy-app.sh <nombre> [carpeta] [opciones]   (nombre: minúsculas, números y guiones)"
dir="."
if [[ $# -gt 0 && "$1" != --* ]]; then dir="$1"; shift; fi
prebuilt=""
args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --prebuilt) prebuilt="${2:-}"; shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
[[ -n "${INSFORGE_SERVER:-}" ]] || die "define INSFORGE_SERVER=usuario@servidor"
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=30 -o StrictHostKeyChecking=accept-new)
[[ -n "${INSFORGE_SSH_KEY:-}" ]] && ssh_opts+=(-i "$INSFORGE_SSH_KEY")

if [[ -n "$prebuilt" ]]; then
  [[ -f "$prebuilt/index.html" ]] || die "'$prebuilt' no tiene index.html"
  src="$prebuilt"
  args+=(--no-build --out .)
  excludes=(--exclude=.env --exclude='.env.*' --exclude=.git)
else
  [[ -d "$dir" ]] || die "no existe la carpeta '$dir'"
  src="$dir"
  excludes=(
    --exclude=node_modules --exclude=.git --exclude=.env --exclude='.env.*' --exclude=.insforge
    --exclude=.next --exclude=.nuxt --exclude=.svelte-kit --exclude=.turbo --exclude=.vercel
    --exclude=.output --exclude=.cache --exclude=coverage --exclude='*.log'
    --exclude=./dist --exclude=./build --exclude=./out
  )
fi

remote="insforge-mp app deploy $(printf '%q ' "$name" ${args[@]+"${args[@]}"})"
size_note="$(du -sh --exclude=node_modules --exclude=.git "$src" 2>/dev/null | cut -f1 || true)"
echo "→ subiendo '$src' ${size_note:+(~$size_note sin node_modules) }a $INSFORGE_SERVER como '$name'"
# COPYFILE_DISABLE: no macOS ._ files. --no-xattrs is GNU-only, so not used.
COPYFILE_DISABLE=1 tar -czf - "${excludes[@]}" -C "$src" . | ssh "${ssh_opts[@]}" "$INSFORGE_SERVER" "$remote"
