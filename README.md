# proxy-vps

Proxy inverso global basado en **Nginx Proxy Manager (NPM)** y Docker para la
orquestación y enrutamiento de múltiples aplicaciones independientes en el VPS.

Funciona como el único punto de entrada (puertos **80/443**) y redirige el
tráfico por dominio a cada aplicación, detrás de **Cloudflare** con cifrado de
extremo a extremo (**Full strict** + **Authenticated Origin Pulls**).

> 🔒 **El hardening de seguridad está en [`SECURITY.md`](SECURITY.md)** — léelo
> antes de exponer el VPS a internet. Cubre el certificado de origen, mTLS,
> firewall (con el detalle de que **Docker se salta ufw**) y el aislamiento del
> panel de administración.

## 🏗️ Arquitectura del Sistema

```text
                    Internet
                       │
                  :80 / :443
                       │
              ┌────────────────────┐
              │ Nginx Proxy Manager│  ← Panel web en :81
              └─────────┬──────────┘
                        │
             red docker: proxy-network
                 ┌──────┼──────────────┐
                 │      │              │
          ┌────────────┐ ┌────────────┐ ┌────────────┐
          │  Página A  │ │  Página B  │ │Uptime Kuma │  ← Dashboard en :3001
          └────────────┘ └────────────┘ └────────────┘
```

`Página A/B` y **Uptime Kuma** están al mismo nivel: el proxy no distingue
entre "una app" y "el monitor", ambos son contenedores en `proxy-network`.
Kuma solo se diferencia en que su puerto no pasa por Cloudflare (ver abajo).

## 📂 Estructura del Proyecto

```text
.
├── docker-compose.yml   # Orquestación de Nginx Proxy Manager + Uptime Kuma
├── SECURITY.md          # Guía de hardening (SSL, mTLS, firewall)
├── scripts/
│   └── firewall.sh      # Allowlist de Cloudflare (ufw + DOCKER-USER)
├── cloudflare/
│   └── README.md        # Cómo obtener la CA de Authenticated Origin Pulls
├── .gitignore           # Ignora data/, letsencrypt/, uptime-kuma-data/, la CA y secretos
├── data/                # (generado) Configuración y BD de NPM — NO se versiona
├── letsencrypt/         # (generado) Certificados SSL — NO se versiona
└── uptime-kuma-data/    # (generado) Configuración y BD de Uptime Kuma — NO se versiona
```

> La red `proxy-network` la crea este compose. Cada aplicación se conecta a ella
> como red **externa** para que el proxy pueda enrutar su tráfico.

## 🚀 Despliegue en el VPS

```bash
# 1. Clonar el repo en el VPS
git clone git@github.com:Nicolino07/proxy-vps.git
cd proxy-vps

# 2. Levantar el proxy
docker compose up -d

# 3. Acceder al panel de administración (solo por túnel SSH, ver SECURITY.md §5)
#    ssh -L 8181:localhost:81 usuario@IP_DEL_VPS  →  http://localhost:8181
#    Credenciales por defecto:
#      Email:    admin@example.com
#      Password: changeme
#    (NPM obliga a cambiarlas en el primer login)
```

## 🔗 Conectar una aplicación al proxy

En el `docker-compose.yml` de cada app:

1. **Eliminar** el mapeo público de `ports:` (el proxy habla con la app por la
   red interna; no debe quedar expuesta al host).
2. Añadir la app a la red externa `proxy-network`.

```yaml
services:
  mi-app:
    # ports:                 # ← eliminar exposición pública
    #   - "3000:3000"
    expose:
      - "3000"               # solo visible dentro de la red docker
    networks:
      - default
      - proxy-network

networks:
  proxy-network:
    external: true
```

Antes de tocar NPM, comprobar que el proxy llega a la app por la red interna:

```bash
docker exec nginx-proxy-manager curl -s http://mi-app:3000 | head -5
```

Luego, en el panel de NPM → **Hosts → Proxy Hosts → Add Proxy Host**:

- **Details:**
  - **Domain Names:** `midominio.com` (Enter) y `www.midominio.com` (Enter):
    cada uno tiene que quedar como etiqueta. Revisar que estén bien escritos
    (un `.con` en vez de `.com` da error 525).
  - **Scheme:** `http` · **Forward Hostname / IP:** nombre del contenedor
    (ej. `mi-app`) · **Forward Port:** puerto interno (ej. `3000`)
  - **Block Common Exploits:** ON
- **SSL:** el certificado Custom de Cloudflare Origin del dominio
  ([`SECURITY.md`](SECURITY.md) §2) · *Force SSL* ON · *HTTP/2* ON ·
  *HSTS* y *HSTS Subdomains* **OFF** (el header sale de `server_proxy.conf`).
- **Advanced:** **vacío**. El mTLS y el resto de la config común salen de
  `data/nginx/custom/server_proxy.conf`; repetirlos acá rompe nginx.

## 🌐 Dominios servidos

| Dominio | Proxy Host → contenedor | Certificado NPM | Notas |
|---|---|---|---|
| `hockeybariloche.com.ar` | contenedor del sitio de hockey | Cloudflare Origin | |
| `asociacionaustraldehockey.com.ar` (+ `www`) | contenedor del sitio de la AAH | Cloudflare Origin | Envía mail con Resend (registros `send.*` y DKIM en Cloudflare) |
| `nvcode.com.ar` + `www` | `nvcode-web:80` ([nvcode-web](https://github.com/Nicolino07/nvcode-web)) | `nvcode-origin` | Página personal |
| `*.nvcode.com.ar` | según el caso | `nvcode-origin` | Subdominios de prueba para clientes (ej. `test.nvcode.com.ar`) |

## ➕ Agregar un dominio nuevo

1. **Cloudflare → Add a domain**, plan Free. DNS:
   - `A @` → IP del VPS, proxied (🟠)
   - `A *` → IP del VPS, proxied (si va a tener subdominios)
   - `CNAME www` → el dominio, proxied
2. **nic.ar → Mis dominios → Delegaciones:** reemplazar por los 2 nameservers que
   da Cloudflare (cada zona puede tener nombres distintos). En un dominio `.ar`
   nuevo la publicación puede tardar horas; se verifica con
   `dig +trace NS dominio`: cuando aparece `dominio. NS xxx.ns.cloudflare.com.`,
   tocar *Check nameservers* en Cloudflare.
3. **Cloudflare SSL/TLS** (ver [`SECURITY.md`](SECURITY.md) §1–3): Full (strict),
   Always Use HTTPS, TLS mín. 1.2, HSTS OFF, **AOP Global ON** (nivel de zona OFF)
   y crear el **certificado de origen** (`dominio` + `*.dominio`). Todo esto es
   gratis: ignorar los carteles de Advanced Certificate Manager / Total TLS.
4. **Si no envía mail:** registros restrictivos (SPF `-all`, DMARC `p=reject`) con
   el asistente de Cloudflare, para que nadie pueda suplantar el dominio.
5. **NPM:** cargar el certificado (SSL Certificates → Custom) y crear el Proxy Host
   como en la sección anterior, **con Advanced vacío**.
6. **Verificar:** el sitio carga en el navegador y el `curl --resolve` del checklist
   de [`SECURITY.md`](SECURITY.md) da `2`. Sumar el dominio a Uptime Kuma.

Un **subdominio** de un dominio existente (ej. `test.nvcode.com.ar`) solo necesita
el paso 5: el `A *` ya lo apunta al VPS, el certificado `*.dominio` lo cubre y la
zona ya tiene AOP. Usar un solo nivel (`cliente-demo.nvcode.com.ar`, no
`cliente.demo.nvcode.com.ar`): el certificado gratis de Cloudflare no cubre más.

## 🩺 Errores frecuentes

| Síntoma | Causa probable |
|---|---|
| **525** SSL handshake failed | El nombre no está (o está mal escrito) en los Domain Names de ningún Proxy Host: NPM responde con su sitio por defecto, sin certificado. |
| **526** Invalid SSL certificate | El host no tiene el certificado de origen de **esa** zona. |
| **502** Bad gateway | NPM no llega al contenedor: nombre/puerto mal, o la app no está en `proxy-network`. |
| **400** No required SSL certificate was sent (vía Cloudflare) | La zona no tiene AOP **Global** activado en Cloudflare. |
| **Internal Error** al guardar un host en NPM | `nginx -t` falla con la config completa; típicamente `ssl_verify_client` duplicado (en Advanced **y** en `server_proxy.conf`). Sacarlo de Advanced en todos los hosts. Si hace falta, comentar temporalmente las líneas del archivo común, limpiar los hosts y restaurar con `git checkout`. |
| `git pull` en el VPS: *local changes would be overwritten* | Se editó algo versionado directo en el VPS sin commitear. Ver `git diff`, llevar lo que sirva al repo y recién después `git checkout -- archivo && git pull`. Regla: todo cambio en el VPS se commitea en el momento. |

## 🔑 SSL — ver SECURITY.md

El SSL del origen se resuelve con un **Cloudflare Origin Certificate** +
**Authenticated Origin Pulls (mTLS)**, no con Let's Encrypt. El procedimiento
completo (borde, certificado, mTLS y firewall) está en [`SECURITY.md`](SECURITY.md).

## 📈 Monitoreo — Uptime Kuma

`docker-compose.yml` levanta **Uptime Kuma** junto a NPM. Es "¿está vivo o
no?" con alertas — el acceso al dashboard sigue el mismo patrón de seguridad
que el panel de NPM: atado a `127.0.0.1:3001`, nunca público, se accede por
túnel SSH (ver [`SECURITY.md`](SECURITY.md#7-uptime-kuma--monitoreo-nunca-público)).

**Primera vez:**

```bash
docker compose up -d
ssh -L 3001:localhost:3001 usuario@IP_DEL_VPS
# abrir http://localhost:3001 y crear el usuario admin
```

**Configurar alertas a Telegram** (Settings → Notifications → Setup Notification):

1. Hablar con [@BotFather](https://t.me/BotFather) en Telegram → `/newbot` → copiar el token.
2. Escribirle cualquier mensaje al bot recién creado (para que pueda responderte).
3. Obtener tu `chat_id`: abrir
   `https://api.telegram.org/bot<TOKEN>/getUpdates` y buscar el campo `chat.id`.
4. En Kuma: tipo *Telegram*, pegar el bot token y el chat ID, **Save**.
5. Marcarla como notificación por defecto para que se aplique a los monitores nuevos.

**Qué monitorear (mínimo):**

- Cada dominio público (hockey, AAH, nvcode, y a futuro el sitio de pagos), como
  monitor tipo *HTTP(s)* apuntando al dominio público (valida también que
  Cloudflare + NPM + mTLS estén sirviendo bien de punta a punta).
- El endpoint de health-check de cada app por su nombre de contenedor interno
  (ej. `http://mi-app:3000/health`) — detecta caídas aunque Cloudflare siga
  respondiendo con una página de error.
- El día que esté el sistema de pagos: el **endpoint del webhook** específicamente
  (si deja de responder, dejás de cobrar sin enterarte) y el certificado SSL
  (Kuma avisa si vence en menos de N días).

**Netdata** cubre "¿por qué se cayó / qué se está por caer?" con métricas de
CPU/RAM/disco/red del host y por contenedor. Mismo patrón de acceso que Kuma:

```bash
ssh -L 19999:localhost:19999 usuario@IP_DEL_VPS
# abrir http://localhost:19999
```

**Configurar alertas a Telegram** (usa el mismo bot y chat ID que ya armaste
para Kuma). Se hace por consola, sin editor interactivo, en un solo comando
(reemplazando `<TOKEN>` y `<CHAT_ID>` por los tuyos):

```bash
docker exec netdata bash -c '
cp -f /usr/lib/netdata/conf.d/health_alarm_notify.conf /etc/netdata/health_alarm_notify.conf
sed -i "s/^SEND_TELEGRAM=.*/SEND_TELEGRAM=\"YES\"/" /etc/netdata/health_alarm_notify.conf
sed -i "s|^TELEGRAM_BOT_TOKEN=.*|TELEGRAM_BOT_TOKEN=\"<TOKEN>\"|" /etc/netdata/health_alarm_notify.conf
sed -i "s/^DEFAULT_RECIPIENT_TELEGRAM=.*/DEFAULT_RECIPIENT_TELEGRAM=\"<CHAT_ID>\"/" /etc/netdata/health_alarm_notify.conf
'
docker compose restart netdata
docker exec -it netdata /usr/libexec/netdata/plugins.d/alarm-notify.sh test
```

El `hostname` del servicio en `docker-compose.yml` (ej. `vps-nico-srv1421620`)
es lo que identifica al servidor dentro del mensaje de Telegram — sin esto,
la alerta te muestra el ID interno del contenedor, ilegible.

**Ajuste de performance (recomendado):** por defecto Netdata recolecta cada
1 segundo y corre detección de anomalías por ML sobre cada métrica, lo cual
en un VPS de 2 cores se notó como ~8-10% de CPU sostenido. Bajarlo a cada 5
segundos y desactivar el ML lo deja en ~2% sin perder las alertas por umbral
(RAM/disco/CPU). **Este archivo vive en un volumen de Docker
(`netdataconfig`), no en el repo — si se recrea el VPS desde cero hay que
volver a crearlo:**

```bash
docker exec netdata bash -c 'cat > /etc/netdata/netdata.conf <<EOF
[global]
    update every = 5

[ml]
    enabled = no
EOF'
docker compose restart netdata
```

Netdata ya trae umbrales por defecto razonables (ej. RAM/disco al 80-90%,
picos de carga) sin que definas nada — con esto alcanza para empezar. Ajustar
umbrales puntuales se hace en `/etc/netdata/health.d/*.conf` si en algún
momento las alertas por defecto resultan muy sensibles o muy laxas.

### ¿Cuándo te avisa por Telegram?

- **Kuma** (cada 60s, 2 reintentos antes de alertar): si `www.hockeybariloche.com.ar`
  o `www.asociacionaustraldehockey.com.ar` dejan de responder, o si el
  certificado SSL de alguno está por vencer.
- **Netdata**: RAM o disco por arriba de ~80-90%, carga de CPU sostenida
  anormal, y otros chequeos de sistema por defecto (swap, inodos, etc.).
- Cada alerta llega en 3 etapas — **warning → critical → recovered** — así
  sabés cuándo empezó el problema y cuándo se resolvió solo.
- **Pendiente:** cuando se integre el sistema de pagos, sumar un monitor de
  Kuma específico para el endpoint del webhook de Mercado Pago.
