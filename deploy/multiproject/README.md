# InsForge multiproject

Muchos proyectos InsForge en un mismo servidor sin levantar un InsForge completo por proyecto.

```
internet ─► Caddy :443 ─┬─► alpha-api (Node) ─► alpha-rest (PostgREST) ─┐
                        └─► beta-api  (Node) ─► beta-rest  (PostgREST) ─┤
                                 │                                      ▼
                                 └──► deno (compartido) ─────► Postgres (compartido)
                                                                ├─ postgres (pg_cron central)
                                                                ├─ p_alpha
                                                                └─ p_beta
```

| Compartido (uno solo) | Por proyecto |
|---|---|
| Postgres 15 (ghcr.io/insforge/postgres) | Base `p_<slug>` y rol de login propio |
| pg_cron, en la base `postgres` | `JWT_SECRET`, `ENCRYPTION_KEY`, API key y anon key |
| Runtime de funciones Deno | Backend Node + PostgREST (sin estado) |
| Proxy Caddy con TLS automático | Volumen de storage y logs |

Cada proyecto tiene sus propios `auth.users`, tablas, RLS, secretos, funciones, schedules y archivos.
Los nombres pueden repetirse entre proyectos.

## Cambios respecto a InsForge OSS

1. `functions/server.ts`: con `MULTI_PROJECT=true` sirve `/t/<base>.<token>/<slug>`.
   El token tiene que coincidir con `mp.deno_token` de esa base. Los secretos se descifran con el
   `app.encryption_key` de esa misma base.
2. `backend/.../legacy-proxy.routes.ts`: conserva la ruta base de `DENO_RUNTIME_URL`.
3. Migración `021`: no crea `pg_cron` si ya existe el esquema `cron` puente.
4. `deploy/multiproject/`: compose central, plantilla por proyecto, el puente de cron
   (`sql/project-init.sql`) y la CLI `insforge-mp`.

Sin `MULTI_PROJECT`, todo se comporta igual que el original.

## Panel web (como la consola de InsForge Cloud)

`https://panel.<dominio>`: login del dueño, lista de proyectos, crear y eliminar, keys, respaldos y logs.
Al abrir un proyecto se carga su **dashboard oficial embebido, sin un segundo login** (SSO).

- **SSO**: la consola firma códigos `project_authorization` de 60 s con su propia llave RSA y publica
  `/.well-known/jwks.json`. Cada backend tiene `CLOUD_API_HOST=http://console:8080` y
  `PROJECT_ID=<slug>`: es el mismo flujo de InsForge Cloud y no hubo que cambiar el backend. El frontend
  reconoce como consola solo a `panel.<su propio dominio base>`.
- **Sin comandos arbitrarios**: la consola no tiene acceso a Docker. Le pide las acciones al `agent`,
  que solo está en la red interna `insforge-mp-ctl` (sin internet ni proyectos) y exige un token. El
  agente acepta una lista cerrada de acciones, valida cada argumento con patrones estrictos y ejecuta
  la CLI con `execFile` (lista de argumentos, sin shell).
- **Protecciones**: cookie HttpOnly/Secure/SameSite=Strict, cabecera CSRF + chequeo de Origin, bloqueo
  de 15 min tras 5 logins fallidos por IP, CSP estricta y confirmación escribiendo el nombre para
  borrar o restaurar. Cada acción queda en `docker logs insforge-mp-console-1`.
- **Etiquetas**: todos los contenedores llevan `com.insforge.mp.managed=true`,
  `com.insforge.mp.project=<slug|_core>` y `com.insforge.mp.component=<api|rest|postgres|...>`.
  Ejemplo: `docker ps --filter label=com.insforge.mp.managed=true`.

```bash
deploy/multiproject/insforge-mp panel            # URL, email y contraseña del panel
deploy/multiproject/insforge-mp panel-password   # genera una contraseña nueva
deploy/multiproject/test-panel.sh <slug>         # 17 pruebas: acceso, CSRF, inyección, SSO, fuerza bruta
```

## Uso

```bash
export MP_DOMAIN=144-22-52-87.sslip.io       # sin dominio: http://<slug>.localhost:$HTTP_PORT
deploy/multiproject/insforge-mp init          # postgres + deno + caddy
deploy/multiproject/insforge-mp build         # imagen del backend desde este repo
deploy/multiproject/insforge-mp new clinica   # ~10-20 s: base, rol, keys, migraciones
deploy/multiproject/insforge-mp keys clinica
deploy/multiproject/insforge-mp list
deploy/multiproject/insforge-mp backup --all  # pg_dump + storage en ~/insforge-mp/backups
deploy/multiproject/test-isolation.sh clinica ventas
```

Enlazar un repo con el CLI oficial:

```bash
npx -y @insforge/cli link --api-base-url https://clinica.144-22-52-87.sslip.io --api-key <API key> -y
```

## Actualizar desde InsForge oficial

```bash
git fetch upstream && git checkout multiproject && git rebase upstream/main
deploy/multiproject/insforge-mp upgrade      # rebuild + recrear proyectos (cada uno migra solo)
```

Si una migración nueva usa `cron.*` de otra forma (por ejemplo `cron.alter_job`), hay que agregar
esa función al puente en `sql/project-init.sql`.

## Límites conocidos

- El rol de cada proyecto es **superusuario**, como el `postgres` de una instalación normal,
  porque las migraciones crean extensiones y roles. Los usuarios finales siguen aislados: JWT,
  claves y PostgREST son distintos por base. Pero quien tenga la **API key de admin** de un proyecto
  podría, con SQL crudo, llegar a otras bases. Entrégala solo a gente de confianza.
- Un solo Postgres es un punto único de falla: respalda con `backup --all` todos los días.
- RAM medida en reposo (WSL, v2.3.5): ~100 MB por proyecto (Node ~80 + PostgREST ~18) más ~185 MB
  fijos (Postgres, Deno y Caddy). Con un stack completo por proyecto eran ~170-240 MB por proyecto.
