#!/usr/bin/env bash
# Kept for compatibility: same as `insforge-client.sh deploy ...`.
#   deploy-app.sh <nombre> [carpeta] [opciones]   (see insforge-client.sh)
exec "$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")/insforge-client.sh" deploy "$@"
