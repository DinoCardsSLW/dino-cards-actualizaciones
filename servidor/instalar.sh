#!/bin/bash
# Instalador del servidor de Dino Cards (Ubuntu 24.04 en DigitalOcean).
# Se pega en la consola del Droplet:
#   curl -fsSL https://raw.githubusercontent.com/DinoCardsSLW/dino-cards-actualizaciones/main/servidor/instalar.sh | bash
# Se puede volver a correr para actualizar el servidor: los datos y la clave no se tocan.
set -euo pipefail
BASE="https://raw.githubusercontent.com/DinoCardsSLW/dino-cards-actualizaciones/main/servidor"
DATOS=/var/lib/dinocards
paso() { echo; echo "==> $*"; }

[ "$(id -u)" = 0 ] || { echo "Hay que correrlo como root."; exit 1; }
echo "=============================================="
echo "  Dino Cards · instalando el servidor"
echo "=============================================="

paso "Zona horaria y memoria de respaldo"
timedatectl set-timezone America/Mexico_City || true
if ! swapon --show | grep -q /swapfile; then
  fallocate -l 1G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

paso "Paquetes del sistema (esto tarda un par de minutos)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q curl ufw gnupg debian-keyring debian-archive-keyring apt-transport-https ca-certificates >/dev/null

paso "Caddy (pone la conexión segura https)"
if ! command -v caddy >/dev/null; then
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' -o /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -q
fi
apt-get install -y -q caddy >/dev/null
caddy version

paso "Programa de Dino Cards"
id dinocards >/dev/null 2>&1 || useradd --system --home "$DATOS" --shell /usr/sbin/nologin dinocards
mkdir -p "$DATOS" && chown dinocards:dinocards "$DATOS" && chmod 700 "$DATOS"
TMP=$(mktemp -d)
curl -fsSL "$BASE/dinocards-servidor?t=$(date +%s)" -o "$TMP/dinocards-servidor"
curl -fsSL "$BASE/dinocards-servidor.sha256?t=$(date +%s)" -o "$TMP/sha"
(cd "$TMP" && echo "$(cut -d' ' -f1 sha)  dinocards-servidor" | sha256sum -c --quiet -) || { echo "El archivo descargado no coincide. Vuelve a intentar."; exit 1; }
install -m 755 "$TMP/dinocards-servidor" /usr/local/bin/dinocards-servidor
rm -rf "$TMP"

cat > /etc/systemd/system/dinocards.service <<'EOF'
[Unit]
Description=Dino Cards · servidor del punto de venta
After=network-online.target
Wants=network-online.target

[Service]
User=dinocards
ExecStart=/usr/local/bin/dinocards-servidor --servidor --datos /var/lib/dinocards
Restart=always
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=/var/lib/dinocards

[Install]
WantedBy=multi-user.target
EOF

# comandos de ayuda
cat > /usr/local/bin/dinocards-clave <<'EOF'
#!/bin/bash
# Crea una clave nueva para el servidor. Los equipos ya conectados siguen funcionando.
set -e
systemctl stop dinocards
C=$(runuser -u dinocards -- /usr/local/bin/dinocards-servidor --servidor --datos /var/lib/dinocards --clave-nueva)
systemctl start dinocards
echo; echo "  Clave nueva del servidor:  $C"; echo "  Guárdala en un lugar seguro."; echo
EOF
cat > /usr/local/bin/dinocards-actualizar <<'EOF'
#!/bin/bash
curl -fsSL "https://raw.githubusercontent.com/DinoCardsSLW/dino-cards-actualizaciones/main/servidor/instalar.sh?t=$(date +%s)" | bash
EOF
# dominio de la tienda: se guarda aparte (/etc/caddy/dinocards-dominio) y este comando lo vuelve a poner
# en Caddy si falta; lo usan la instalación y la revisión de cada 15 minutos (1.47.1)
cat > /usr/local/bin/dinocards-dominio <<'EOF'
#!/bin/bash
CF=/etc/caddy/Caddyfile; F=/etc/caddy/dinocards-dominio
exec 9>/run/dinocards-dominio.lock; flock -w 60 9 || exit 0
[ -f "$F" ] && [ -f "$CF" ] || exit 0
DOM=$(tr -cd 'a-z0-9.-' < "$F")
[ -n "$DOM" ] || exit 0
grep -q '^# dominio-inicio' "$CF" && grep -q "^www\.$DOM {" "$CF" && exit 0
cp "$CF" "$CF.antes-dominio"
sed -i '/^# dominio-inicio/,/^# dominio-fin/d' "$CF"
printf '# dominio-inicio\nwww.%s {\n\tencode zstd gzip\n\treverse_proxy 127.0.0.1:47652\n}\n%s {\n\tredir https://www.%s{uri} permanent\n}\n# dominio-fin\n' "$DOM" "$DOM" "$DOM" >> "$CF"
if ! caddy validate --config "$CF" --adapter caddyfile >/dev/null 2>&1; then cp "$CF.antes-dominio" "$CF"; echo "No pude volver a poner el dominio $DOM (configuración no válida)."; exit 1; fi
systemctl reload caddy 2>/dev/null || systemctl restart caddy
echo "Dominio www.$DOM conectado otra vez."
EOF
# actualización automática: cada 15 min revisa si hay versión nueva; la instala solo si viene
# firmada por Dino Cards y cuando no hay ventas en curso (5 min sin guardar) o de 2 a 5 de la mañana.
# Con "ahora" (botón "Actualizar servidor" del punto de venta, 2.17.0) no espera y va anotando cómo va.
cat > /usr/local/bin/dinocards-auto-actualizar <<'EOF'
#!/bin/bash
set -uo pipefail
BASE="https://raw.githubusercontent.com/DinoCardsSLW/dino-cards-actualizaciones/main/servidor"
BIN=/usr/local/bin/dinocards-servidor
ESTADO=/run/dinocards-actualizar.estado
AHORA=0; [ "${1:-}" = ahora ] && AHORA=1
est() { [ $AHORA = 1 ] || return 0; printf '%s|%s|%s\n' "$1" "$(date +%s)" "$2" > "$ESTADO.n" && chmod 644 "$ESTADO.n" && mv -f "$ESTADO.n" "$ESTADO"; }
[ $AHORA = 1 ] && rm -f /var/lib/dinocards/actualizar-pedido
exec 8>/run/dinocards-actualizar.lock
if [ $AHORA = 1 ]; then est trabajando "Buscando la versión nueva…"; flock -w 400 8 || { est error "Ya hay otra actualización en curso; intenta en unos minutos."; exit 0; }; else flock -n 8 || exit 0; fi
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
/usr/local/bin/dinocards-dominio 8>&- || true
curl -fsS --max-time 30 "$BASE/dinocards-servidor.sha256?t=$(date +%s)" -o "$TMP/sha" || { est error "No hubo conexión con GitHub; intenta en un momento."; exit 0; }
NUEVO=$(cut -d' ' -f1 "$TMP/sha")
ACTUAL=$(sha256sum "$BIN" | cut -d' ' -f1)
[ -n "$NUEVO" ] && [ "$NUEVO" != "$ACTUAL" ] || { est al_dia "El servidor ya tiene la última versión."; exit 0; }
H=$((10#$(date +%H)))
IN=$(curl -fsS --max-time 5 http://127.0.0.1:47652/api/salud | grep -o '"inactivo":[0-9]*' | cut -d: -f2)
if [ $AHORA = 0 ] && [ "${IN:-9999}" -lt 300 ] && ! [ "$H" -ge 2 -a "$H" -lt 5 ]; then echo "Hay una versión nueva; hay movimiento en la tienda, se instala más tarde."; exit 0; fi
est trabajando "Descargando la versión nueva…"
curl -fsS --max-time 300 "$BASE/dinocards-servidor?t=$(date +%s)" -o "$TMP/bin" || { est error "Se cortó la descarga; intenta otra vez."; exit 0; }
curl -fsS --max-time 30 "$BASE/dinocards-servidor.sig?t=$(date +%s)" -o "$TMP/sig" || { est error "Se cortó la descarga; intenta otra vez."; exit 0; }
echo "$NUEVO  $TMP/bin" | sha256sum -c --quiet - || { echo "Descarga incompleta; se intenta más tarde."; est error "GitHub todavía está repartiendo la versión nueva; intenta en 5 minutos."; exit 0; }
if ! "$BIN" --verificar "$TMP/bin" "$TMP/sig" >/dev/null; then echo "FIRMA INVÁLIDA: la versión descargada no se instala."; est error "La versión descargada no trae la firma de Dino Cards, así que no se instaló."; exit 1; fi
chmod 755 "$TMP/bin"
VER=$("$TMP/bin" --version)
cp -p "$BIN" "$BIN.anterior"
install -m 755 "$TMP/bin" "$BIN"
est reiniciando "Reiniciando el servidor con la versión $VER…"
systemctl restart dinocards
for i in 1 2 3 4 5 6 7 8 9 10; do sleep 2; curl -fsS --max-time 3 http://127.0.0.1:47652/api/salud >/dev/null 2>&1 && { echo "Servidor actualizado a la versión $VER."; est listo "Servidor actualizado a la versión $VER."; exit 0; }; done
echo "La versión $VER no arrancó; se regresa a la anterior."
install -m 755 "$BIN.anterior" "$BIN"
systemctl restart dinocards
est error "La versión $VER no arrancó, así que el servidor regresó a la anterior. Avísale a quien te da soporte."
exit 1
EOF
cat > /etc/systemd/system/dinocards-actualizar.service <<'EOF'
[Unit]
Description=Dino Cards · revisar actualizaciones del servidor
After=network-online.target dinocards.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/dinocards-auto-actualizar
EOF
cat > /etc/systemd/system/dinocards-actualizar.timer <<'EOF'
[Unit]
Description=Dino Cards · revisar actualizaciones cada 15 minutos

[Timer]
OnBootSec=5min
OnUnitActiveSec=15min
RandomizedDelaySec=60

[Install]
WantedBy=timers.target
EOF
# botón "Actualizar servidor" (2.17.0): el punto de venta deja un aviso vacío y esto lo atiende al momento
cat > /etc/systemd/system/dinocards-pedido.service <<'EOF'
[Unit]
Description=Dino Cards · actualizar el servidor cuando se pide desde el punto de venta
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/dinocards-auto-actualizar ahora
EOF
cat > /etc/systemd/system/dinocards-pedido.path <<'EOF'
[Unit]
Description=Dino Cards · esperar el botón Actualizar servidor

[Path]
PathExists=/var/lib/dinocards/actualizar-pedido

[Install]
WantedBy=multi-user.target
EOF
rm -f /var/lib/dinocards/actualizar-pedido
# el dominio se revisa en cuanto cambia la configuración de Caddy, y además cada minuto (1.47.1)
cat > /etc/systemd/system/dinocards-dominio.service <<'EOF'
[Unit]
Description=Dino Cards · mantener conectado el dominio de la tienda

[Service]
Type=oneshot
ExecStart=/usr/local/bin/dinocards-dominio
EOF
cat > /etc/systemd/system/dinocards-dominio.path <<'EOF'
[Unit]
Description=Dino Cards · vigilar la configuración de Caddy

[Path]
PathChanged=/etc/caddy/Caddyfile

[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/dinocards-dominio.timer <<'EOF'
[Unit]
Description=Dino Cards · revisar el dominio cada minuto

[Timer]
OnBootSec=1min
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target
EOF
chmod 755 /usr/local/bin/dinocards-clave /usr/local/bin/dinocards-actualizar /usr/local/bin/dinocards-auto-actualizar /usr/local/bin/dinocards-dominio

CLAVE=""
if [ ! -f "$DATOS/servidor.json" ]; then
  CLAVE=$(runuser -u dinocards -- /usr/local/bin/dinocards-servidor --servidor --datos "$DATOS" --clave-nueva)
fi
systemctl daemon-reload
systemctl enable dinocards >/dev/null 2>&1
systemctl enable --now dinocards-actualizar.timer >/dev/null 2>&1
systemctl enable --now dinocards-pedido.path >/dev/null 2>&1
systemctl enable --now dinocards-dominio.path dinocards-dominio.timer >/dev/null 2>&1
systemctl restart dinocards

paso "Dirección pública"
IP=$(curl -fsS --max-time 5 http://169.254.169.254/metadata/v1/interfaces/public/0/ipv4/address 2>/dev/null || true)
[ -n "$IP" ] || IP=$(curl -fsS --max-time 8 https://api.ipify.org)
echo "IP: $IP"

# si ya se conectó el dominio de la tienda (dominio.sh), se recuerda para volver a ponerlo
if [ ! -s /etc/caddy/dinocards-dominio ] && [ -f /etc/caddy/Caddyfile ]; then
  D=$(sed -n 's/^www\.\([a-z0-9.-]*\) {$/\1/p' /etc/caddy/Caddyfile | head -1)
  if [ -n "$D" ]; then echo "$D" > /etc/caddy/dinocards-dominio; fi
fi
cat > /etc/caddy/Caddyfile <<EOF
# Dino Cards: conexión segura por IP (certificado de Let's Encrypt de 6 días, se renueva solo)
https://$IP {
	tls {
		issuer acme {
			profile shortlived
		}
	}
	encode zstd gzip
	reverse_proxy 127.0.0.1:47652
}
http://$IP {
	redir https://$IP{uri} permanent
}
EOF
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
systemctl enable caddy >/dev/null 2>&1
systemctl restart caddy
/usr/local/bin/dinocards-dominio || echo "Aviso: no se pudo volver a conectar el dominio; corre dominio.sh."

paso "Firewall (solo consola, http y https)"
ufw allow OpenSSH >/dev/null
ufw allow 80/tcp >/dev/null
ufw allow 443/tcp >/dev/null
ufw --force enable >/dev/null

paso "Esperando el certificado seguro (hasta 3 minutos)"
OK=""
for i in $(seq 1 36); do
  if curl -fsS --max-time 5 "https://$IP/api/salud" >/dev/null 2>&1; then OK=1; break; fi
  sleep 5
done

echo
echo "=============================================="
if [ -n "$OK" ]; then
  echo "  ¡Listo! El servidor de Dino Cards ya funciona."
else
  echo "  El programa ya corre, pero el certificado seguro"
  echo "  todavía no llega. Espera unos minutos y revisa con:"
  echo "    journalctl -u caddy --no-pager | tail -20"
fi
echo
echo "  Dirección:  https://$IP"
echo "  Versión:    $(/usr/local/bin/dinocards-servidor --version) (se actualiza sola)"
if [ -n "$CLAVE" ]; then
  echo "  Clave del servidor:  $CLAVE"
  echo
  echo "  Guarda la clave en un lugar seguro: se pide una vez"
  echo "  en cada computadora o celular."
else
  echo "  La clave del servidor no cambió."
  echo "  Si la perdiste, crea una nueva con:  dinocards-clave"
fi
echo "=============================================="
