# 🔒 Guía de Seguridad — Hardening del origen tras Cloudflare

Objetivo: que el VPS **solo** sea accesible a través de Cloudflare, cifrado de
extremo a extremo, con el panel de administración fuera de internet. Aunque
alguien descubra la IP del VPS, no debe poder tocar el origen directamente.

Capas (todas suman, de borde a origen):

1. **Cloudflare Full (strict)** — cifrado Cloudflare ↔ origen validado.
2. **Cloudflare Origin Certificate** — cert del origen que solo Cloudflare confía.
3. **Authenticated Origin Pulls (mTLS)** — el origen rechaza lo que no venga de Cloudflare.
4. **Firewall (DOCKER-USER)** — a nivel red, solo IPs de Cloudflare llegan a 80/443.
5. **Panel NPM atado a localhost** — el `:81` nunca sale a internet.

---

## 1. Cloudflare — configuración de borde

Panel de Cloudflare, por cada dominio (zona):

- **SSL/TLS → Overview → Full (strict)**
- **SSL/TLS → Edge Certificates:**
  - *Always Use HTTPS* → ON
  - *Minimum TLS Version* → 1.2 (idealmente 1.3)
  - *HSTS* → **OFF en Cloudflare.** El header lo pone el origen, desde
    [`data/nginx/custom/server_proxy.conf`](data/nginx/custom/server_proxy.conf)
    (versionado, con rampa de `max-age`). Activarlo también acá duplicaría la fuente.
- **Nunca usar el modo "Flexible":** Cloudflare hablaría HTTP con el origen y el
  *Force SSL* que los Proxy Hosts tienen activado en NPM respondería con un
  redirect a HTTPS en cada pedido (bucle). *Force SSL* en NPM es redundante
  (Cloudflare ya fuerza HTTPS y solo él llega al origen) pero inofensivo en Full
  (strict); se deja ON junto con *HTTP/2 Support* en todos los hosts, por
  uniformidad. *HSTS* de NPM siempre OFF.
- **SSL/TLS → Origin Server → Authenticated Origin Pulls** → **Global** ON
  (certificado de Cloudflare, el que valida `origin-pull-ca.pem`).
  ⚠️ **"Nivel de zona" OFF**: esa variante presenta un certificado que subís vos
  y tiene prioridad sobre el global; activada sin certificado propio (como
  estuvo hockey por error) es, en el mejor caso, inútil. Ver sección 3.

## 2. Certificado de Origen (Cloudflare Origin CA)

En vez de Let's Encrypt, usamos un cert que **solo Cloudflare confía** (válido 15 años):

1. Cloudflare → **SSL/TLS → Origin Server → Create Certificate**.
2. Deja *Generate private key and CSR with Cloudflare*, hostnames `dominio` y
   `*.dominio` (ej. `nvcode.com.ar`, `*.nvcode.com.ar`). El comodín cubre **un
   solo nivel**: sirve para `test.nvcode.com.ar`, no para `a.b.nvcode.com.ar`.
3. Copia el **Origin Certificate** y la **Private Key** a dos archivos **en tu PC**
   (ej. `dominio.pem` y `dominio.key`), fuera de cualquier repo. ⚠️ La clave
   privada se muestra **una sola vez**; guardala en un gestor de contraseñas.
4. En NPM: **SSL Certificates → Add SSL Certificate → Custom** → subí la key y el
   cert desde tu PC (Intermediate vacío). Nombre sugerido: `dominio-origin`.
5. En el Proxy Host (pestaña SSL) elige ese certificado. **No** actives “Request
   a new certificate” (ya no usamos Let's Encrypt para el origen).

> Ventaja: sin dependencia de renovaciones ni del DNS challenge, y el origen solo
> sirve tráfico confiado por Cloudflare.

## 3. Authenticated Origin Pulls (mTLS) en NPM

Hace que NPM **rechace** toda conexión que no presente el certificado cliente de
Cloudflare. Es la defensa clave contra el bypass del origen.

1. Descargar la CA de Cloudflare (ver [`cloudflare/README.md`](cloudflare/README.md)):
   ```bash
   curl -fsSL https://developers.cloudflare.com/ssl/static/authenticated_origin_pull_ca.pem \
     -o cloudflare/origin-pull-ca.pem
   ```
   `docker-compose.yml` ya la monta en `/etc/nginx/cloudflare/origin-pull-ca.pem`.

2. Activar **Authenticated Origin Pulls** en Cloudflare en **cada zona** que sirve
   este proxy (SSL/TLS → Servidor de origen, variante global / certificado de
   Cloudflare). ⚠️ Una zona sin AOP queda caída con error 400 en cuanto se aplica
   el paso 3.

3. El mTLS ya está aplicado a **todos** los Proxy Hosts desde
   [`data/nginx/custom/server_proxy.conf`](data/nginx/custom/server_proxy.conf)
   (versionado). **No** pegar `ssl_client_certificate` / `ssl_verify_client` en la
   pestaña **Advanced** de NPM: nginx falla por directiva duplicada. Aplicar:
   ```bash
   git pull
   docker exec nginx-proxy-manager nginx -t && docker exec nginx-proxy-manager nginx -s reload
   ```

4. Verificar desde el VPS, salteando Cloudflare (debe imprimir el mensaje de rechazo):
   ```bash
   curl -sk --resolve DOMINIO:443:127.0.0.1 https://DOMINIO/ | grep -o "No required SSL certificate was sent"
   ```

> Al sumar un dominio nuevo: activar AOP en su zona de Cloudflare **antes** de
> crear el Proxy Host. El mTLS se le aplica solo.

## 4. Firewall — solo Cloudflare a 80/443

⚠️ **Docker se salta ufw.** Los puertos publicados por contenedores se filtran en
la cadena `DOCKER-USER`, no con `ufw allow`. El script
[`scripts/firewall.sh`](scripts/firewall.sh) hace ambas capas.

```bash
# Averiguar la interfaz pública
ip -o -4 route show to default        # ej: "default via ... dev eth0"

# Ejecutar DESPUÉS de docker compose up -d
WAN_IF=eth0 SSH_PORT=22 sudo ./scripts/firewall.sh
```

Qué hace:
- ufw: permite SSH, deniega el resto del tráfico entrante al host.
- `DOCKER-USER`: permite 80/443 **solo** desde los rangos de Cloudflare (IPv4+IPv6),
  descarta el resto. Los rangos se descargan de cloudflare.com; si la descarga
  falla, se usan `cloudflare/ips-v4.txt` y `cloudflare/ips-v6.txt` (versionados).

**Persistencia y rangos nuevos:** `scripts/systemd/cloudflare-firewall.service`
corre el script (con `SETUP_UFW=0`, sin tocar ufw) al arrancar el VPS y cada vez
que arranca Docker. `cloudflare-firewall.timer` lo repite una vez por semana.
Instalación (las unidades quedan enlazadas al repo, no copiadas):

```bash
systemctl link /root/proyectos/proxy-vps/scripts/systemd/cloudflare-firewall.service \
               /root/proyectos/proxy-vps/scripts/systemd/cloudflare-firewall.timer
systemctl enable cloudflare-firewall.service cloudflare-firewall.timer
systemctl start cloudflare-firewall.service cloudflare-firewall.timer
```

Si Cloudflare publica rangos nuevos, el script los aplica igual y lo avisa en
`journalctl -u cloudflare-firewall`: en ese caso, actualizar los `ips-v*.txt` del repo.

**IPv6:** `proxy-network` no tiene IPv6, así que Docker atiende `[::]:80/443` con
`docker-proxy`. Ese tráfico entra por la cadena INPUT (no por `DOCKER-USER`) y ufw
lo descarta, porque solo permite SSH. Si algún día se activa IPv6 en la red, la
cadena IPv6 de `DOCKER-USER` pasa a ser la que filtra.

**Verificación** (desde una máquina fuera de Cloudflare):

```bash
curl -m5 http://IP_DEL_VPS/          # debe agotar el tiempo
curl -m5 -k https://IP_DEL_VPS/      # debe agotar el tiempo
curl -I https://www.dominio.com.ar/  # debe responder (pasa por Cloudflare)
```

## 5. Panel de NPM — nunca público

En `docker-compose.yml` el panel está atado a `127.0.0.1:81:81`, así que no sale
a internet. Se accede por túnel SSH desde tu máquina:

```bash
ssh -L 8181:localhost:81 usuario@IP_DEL_VPS
# luego abrir en el navegador: http://localhost:8181
```

> Del lado de tu PC se usa `8181` porque en Linux los puertos < 1024 requieren
> root para el túnel. En el VPS sigue siendo el `:81`.

**Primer login** (cambiar de inmediato): `admin@example.com` / `changeme`.
Guardá las credenciales en un gestor de contraseñas.

**Resetear la contraseña olvidada** (sin perder la configuración). En el VPS,
dentro de `proxy-vps/`, **de a un comando** (si se pegan juntos, `read` toma
la línea siguiente como contraseña):

```bash
cp data/database.sqlite data/database.sqlite.bak
apt install -y sqlite3
sqlite3 data/database.sqlite "SELECT id, email FROM user WHERE is_deleted = 0;"   # id y email de login

read -s -p "Nueva clave NPM: " P; echo        # escribir SOLO la clave (no se ve en pantalla)
HASH=$(docker exec -w /app -e P="$P" nginx-proxy-manager node -e "console.log(require('bcrypt').hashSync(process.env.P, 13))"); unset P; echo "$HASH"   # debe empezar con $2b$13$

# Copiar tal cual: '$HASH' es la variable y 'password' es literal (cambiar el 1 si el id es otro)
sqlite3 data/database.sqlite "UPDATE auth SET secret = '$HASH' WHERE user_id = 1 AND type = 'password';"
docker compose restart nginx-proxy-manager
```

Login con el email del `SELECT` y la clave en texto normal (no el hash). Si
funciona: `rm data/database.sqlite.bak`.

## 6. Acceso a la base de datos (pgAdmin) por túnel SSH

La DB de cada app debe publicarse **solo en localhost** del VPS, nunca en
`0.0.0.0`. En la Página A ya está así:

```yaml
  db:
    ports:
      - "127.0.0.1:5434:5432"   # solo localhost → accesible vía túnel SSH
```

Desde tu PC, abrir el túnel y conectar pgAdmin a `localhost:5434`:

```bash
ssh -L 5434:localhost:5434 usuario@IP_DEL_VPS
```

pgAdmin → Host `localhost`, Port `5434`, credenciales del `.env`. El puerto 5434
no se expone a internet y el firewall no necesita abrirlo (el tráfico viaja
dentro de la conexión SSH). ⚠️ Nunca cambiar el binding a `0.0.0.0:5434`.

## 7. Uptime Kuma — monitoreo, nunca público

Igual que el panel de NPM: el dashboard queda atado a `127.0.0.1:3001` y se
accede por túnel SSH, no por Cloudflare/NPM.

```bash
ssh -L 3001:localhost:3001 usuario@IP_DEL_VPS
# luego abrir en el navegador: http://localhost:3001
```

Al estar en `proxy-network`, Kuma puede monitorear a los demás contenedores
por su nombre (ej. `http://mi-app:3000/health`) sin depender de que Cloudflare
o el DNS público estén arriba — importante para no perder la alerta justo
cuando falla la parte pública del sistema.

**Primer login:** lo pide Kuma al abrir el dashboard por primera vez (no hay
usuario por defecto). Elegí email/password fuertes ahí mismo.

## 8. Netdata — métricas de recursos, nunca público

Mismo patrón: dashboard atado a `127.0.0.1:19999`, acceso por túnel SSH.

```bash
ssh -L 19999:localhost:19999 usuario@IP_DEL_VPS
# luego abrir en el navegador: http://localhost:19999
```

Monta `/proc`, `/sys` y el socket de Docker **de solo lectura** para poder leer
métricas del host y de cada contenedor sin poder modificarlos. Los `cap_add`/
`security_opt` del compose son los que Netdata pide oficialmente para leer
esas métricas — no le dan privilegios de escritura sobre el host.

Las alertas (RAM/disco/CPU) se configuran dentro del contenedor, en
`health_alarm_notify.conf`, con el mismo bot de Telegram que ya usa Kuma.

---

## ✅ Checklist de verificación

- [ ] Cada dominio responde vía Cloudflare (`curl -I https://dominio`).
- [ ] mTLS rechaza el acceso directo en cada dominio. En el VPS, cada uno debe dar `2`:
      ```bash
      for d in nvcode.com.ar hockeybariloche.com.ar asociacionaustraldehockey.com.ar; do
        echo -n "$d: "; curl -sk --resolve $d:443:127.0.0.1 https://$d | grep -c "No required SSL"
      done
      ```
- [ ] Puerto 81 no accesible desde internet (`nmap`/navegador externo).
- [ ] Cada zona en Cloudflare: Full (strict) + AOP **Global** ON y "nivel de zona" OFF.
- [ ] Ningún Proxy Host tiene `ssl_verify_client` en Advanced (el mTLS sale de `server_proxy.conf`).
- [ ] `sudo iptables -L DOCKER-USER -n` muestra la allowlist de Cloudflare.
- [ ] Firewall se re-aplica tras reboot.
- [ ] DB accesible por túnel SSH (`localhost:5434`) y **no** desde internet.
- [ ] Uptime Kuma accesible por túnel SSH (`localhost:3001`) y **no** desde internet.
- [ ] Netdata accesible por túnel SSH (`localhost:19999`) y **no** desde internet.
