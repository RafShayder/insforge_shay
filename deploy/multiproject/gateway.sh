# shellcheck shell=bash
# Restricted entry point for AI agents (sourced by insforge-mp).
#
# The agents' SSH key is installed with a forced command:
#   restrict,command="/usr/local/bin/insforge-mp gateway" ssh-ed25519 AAAA... insforge-agents
# so whatever the client asks for arrives in $SSH_ORIGINAL_COMMAND. The client
# (insforge wrapper) sends `insforge-mp gw <base64 of NUL-separated argv>`;
# arguments are decoded into an array and never parsed by a shell.
#
# Allowed: list, new <slug>, keys <slug>, backup <slug>,
#          app list|info|logs|env|restart|start|stop|rollback|deploy ...
# Everything else (destroy, restore, psql, app remove, a shell, scp, port
# forwarding) is refused. Each call is logged in $MP_HOME/gateway.log.

gw_deny() { echo "denegado: $*  (la llave de agentes solo permite: list, new, keys, backup, app list|info|logs|env|restart|start|stop|rollback|deploy)" >&2; exit 126; }

cmd_gw() { # base64
  local b64="${1:-}"
  [[ "$b64" =~ ^[A-Za-z0-9+/=]{1,8000}$ ]] || gw_deny "formato inválido"
  local -a argv=()
  mapfile -d '' -t argv < <(printf '%s' "$b64" | base64 -d 2>/dev/null)
  [[ ${#argv[@]} -ge 1 ]] || gw_deny "comando vacío"
  local a
  for a in "${argv[@]}"; do [[ ${#a} -le 2000 ]] || gw_deny "argumento demasiado largo"; done
  case "${argv[0]}" in
    list|ls)
      [[ ${#argv[@]} -eq 1 ]] || gw_deny "list no lleva argumentos" ;;
    new|keys|backup)
      [[ ${#argv[@]} -eq 2 ]] || gw_deny "${argv[0]} <slug>"
      need_slug "${argv[1]}" ;;
    app)
      case "${argv[1]:-}" in
        list|ls|info|logs|env|restart|start|stop|rollback|deploy) ;;
        *) gw_deny "app ${argv[1]:-}" ;;
      esac ;;
    *) gw_deny "${argv[0]}" ;;
  esac
  load_core
  printf '%s %s %s\n' "$(date -Iseconds)" "${SSH_CLIENT%% *}" "$(printf '%q ' "${argv[@]}" | cut -c1-300)" >> "$MP_HOME/gateway.log"
  exec "$MPDIR/insforge-mp" "${argv[@]}"
}

# Manage agent keys in ~/.ssh/authorized_keys (tagged "insforge-agent:<name>").
cmd_agent_key() {
  local ak="$HOME/.ssh/authorized_keys" sub="${1:-}"
  case "$sub" in
    add)
      local file="${2:-}" name="${3:-agents}" key
      [[ -f "$file" ]] || die "uso: insforge-mp agent-key add <archivo.pub> [nombre]"
      [[ "$name" =~ ^[a-z0-9-]{1,30}$ ]] || die "nombre inválido"
      key="$(awk '{print $1" "$2}' "$file" | head -1)"
      [[ "$key" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+)\ [A-Za-z0-9+/=]+$ ]] || die "no parece una llave pública SSH"
      grep -qF "${key#* }" "$ak" 2>/dev/null && die "esa llave ya está en authorized_keys (quítala antes si quieres restringirla)"
      mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
      echo "restrict,command=\"/usr/local/bin/insforge-mp gateway\" $key insforge-agent:$name" >> "$ak"
      chmod 600 "$ak"
      echo "Llave de agentes '$name' añadida (solo comandos permitidos; sin shell, scp ni túneles)." ;;
    list)
      grep -o 'insforge-agent:[a-z0-9-]*' "$ak" 2>/dev/null | cut -d: -f2 || true ;;
    remove)
      local name="${2:-}"; [[ "$name" =~ ^[a-z0-9-]{1,30}$ ]] || die "uso: insforge-mp agent-key remove <nombre>"
      grep -q " insforge-agent:$name\$" "$ak" || die "no existe la llave '$name'"
      grep -v " insforge-agent:$name\$" "$ak" > "$ak.tmp" && chmod 600 "$ak.tmp" && mv "$ak.tmp" "$ak"
      echo "Llave '$name' eliminada." ;;
    *) die "uso: insforge-mp agent-key add <archivo.pub> [nombre] | list | remove <nombre>" ;;
  esac
}

cmd_gateway() { # forced command: only `insforge-mp gw <b64>` is accepted
  local c="${SSH_ORIGINAL_COMMAND:-}"
  [[ "$c" =~ ^insforge-mp\ gw\ ([A-Za-z0-9+/=]+)$ ]] || gw_deny "${c:0:80}"
  cmd_gw "${BASH_REMATCH[1]}"
}
