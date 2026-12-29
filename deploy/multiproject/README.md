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

## Webs (frontends y apps Node)

Cada web se publica en `https://<nombre>.web.<MP_DOMAIN>`, con HTTPS automático.
`apps-setup.sh` prepara el servidor; `server-setup.sh` ya lo llama.

- **static** (Vite, React, Astro…): se compila en el servidor y Caddy sirve la carpeta de salida.
  Las rutas desconocidas van a `index.html` (SPA), salvo con `--no-spa`.
- **node** (Next.js, Express, Nuxt SSR…): se compila y la ejecuta pm2 en un puerto privado
  (4001-4999). La app debe escuchar en `process.env.PORT`. Esos puertos solo los alcanza el
  proxy; desde internet siguen visibles solo 22, 80 y 443.

Todo vive en `/srv/insforge-apps/<nombre>/`, es del usuario `insforge-apps` (sin sudo ni Docker)
y se guardan los últimos 3 releases. Si una app node no arranca, el deploy vuelve solo al release anterior.

Desde tu equipo (Linux, macOS, WSL o Git Bash):

```bash
export INSFORGE_SERVER=ubuntu@144.22.52.87 INSFORGE_SSH_KEY=~/.ssh/oracle.key
deploy-app.sh tienda ./tienda --kind static --project tienda     # inyecta URL + anon key del proyecto
deploy-app.sh tienda-api ./api --kind node --project tienda --server-key
deploy-app.sh landing --prebuilt ./dist --kind static            # sube solo lo ya compilado
```

Nunca se suben `node_modules`, `.git`, `.env*`, `.insforge` (tiene la API key de admin) ni las
carpetas de build. Con `--project` se escriben `INSFORGE_URL` e `INSFORGE_ANON_KEY` con los prefijos
`VITE_`, `NEXT_PUBLIC_`, `PUBLIC_`, `REACT_APP_` y `EXPO_PUBLIC_`. `--server-key` añade
`INSFORGE_API_KEY`, sin prefijo.

En el servidor:

```bash
insforge-mp app list
insforge-mp app env tienda set STRIPE_KEY=sk_...   # node: aplicar con 'app restart'
insforge-mp app logs|restart|stop|rollback|info tienda
insforge-mp app remove tienda
```

El panel muestra las webs con su link, estado y logs, y permite reiniciarlas, detenerlas o eliminarlas
(los deploys van por SSH). El agente del panel no tiene permisos sobre pm2 ni sobre `/srv/insforge-apps`:
deja una solicitud en `~/insforge-mp/app-requests/`, y `insforge-mp-apps.path` (systemd) la ejecuta en el
host. Solo acepta `remove|restart|stop` con un nombre válido y deja registro en `~/insforge-mp/app-requests.log`.

Eliminar en el panel pide dos pasos: un resumen de lo que se borra (con casillas) y escribir el nombre exacto.
Al eliminar un proyecto se puede borrar también sus webs (marcado por defecto) y sus respaldos (desmarcado;
si no, expiran a los 14 días).

## Agentes de IA (llave restringida)

Los agentes usan `insforge-client.sh` (en la skill se llama `insforge`) con una llave propia,
instalada con un comando forzado. Solo pueden ejecutar `list`, `new`, `keys`, `backup` y
`app list|info|logs|env|restart|start|stop|rollback|deploy`. No tienen shell, `scp`, túneles,
borrados ni restauraciones. Cada llamada queda en `~/insforge-mp/gateway.log`.

```bash
insforge-mp agent-key add agentes.pub claude     # en el servidor
insforge-mp agent-key list | remove claude
insforge-client.sh link clinica                  # en tu equipo: enlaza el CLI de InsForge en un paso
insforge-client.sh deploy clinica-web . --kind node --project clinica --env-file .env.production
```

Las migraciones, funciones y el storage no usan SSH: van con `npx @insforge/cli` por HTTPS.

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
