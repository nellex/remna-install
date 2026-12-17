#!/usr/bin/env bash
# Remnawave Node with nginx on a new Debian 13 amd64 server with two IPv4 addresses.
set +x
set -Eeuo pipefail
umask 077

readonly STATE_DIR=/opt/remna-install
readonly NODE_DIR=/opt/remnanode
readonly WS_PORT=27020 TCP_PORT=27021 HTTP_PORT=18080
readonly NODE_IMAGE=remnawave/node@sha256:3d5fde656a36920f53c5c080f2dc821df8318f453803b07c4e5242752a549d69
NAME='' MGMT_IP='' CLIENT_IP='' CLIENT_PREFIX='' IFACE='' WS_DOMAIN='' TCP_DOMAIN='' WS_PATH='' NODE_PORT='' EMAIL=''
SECRET_FILE='' RENDER_DIR='' WORK_DIR='' MODE=install NON_INTERACTIVE=0 PHASE=arguments

die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }
cleanup() { if [[ -n $WORK_DIR ]]; then rm -rf -- "$WORK_DIR"; fi; }
on_error() { printf 'Установка остановлена: этап %s, строка %s. Исправьте причину и повторите ту же команду.\n' "$PHASE" "$1" >&2; }

usage() {
    cat <<'HELP'
Использование: bash install.sh [параметры]
Без параметров — интерактивная установка через /dev/tty.

  --name NAME            имя ноды для панели, например node01
  --mgmt-ip IP           IP A: панель и выход. По умолчанию src default route
  --client-ip IP         IP B: клиентские 80/443; должен быть выделен провайдером
  --client-prefix N      маска IP B по данным провайдера; не угадывается
  --interface eth0       интерфейс IP A; обычно определяется автоматически
  --ws-domain DOMAIN     домен WebSocket, A-запись на IP B
  --tcp-domain DOMAIN    отдельный домен TCP/TLS, A-запись на IP B
  --ws-path /PATH        по умолчанию случайный путь, сохраняется между запусками
  --node-port PORT       API ноды на IP A, по умолчанию 2112
  --email EMAIL          email Let's Encrypt
  --secret-file PATH     файл с SECRET_KEY из панели (не hex-ключ собственного изготовления)
  --non-interactive      вместо вопросов завершаться при нехватке параметров
  --render DIR           только создать конфиги и таблицу в DIR; без root/сети/секретов
  --summary              вывести сохранённую таблицу установленной ноды
  --help                 эта справка

Только новый Debian 13 amd64 или повторный запуск этой установки.
Существующие nginx/remnanode без состояния этого установщика не перезаписываются.
SSH, firewall, default route и основная конфигурация сети не изменяются.
HELP
}

parse_args() {
    while (($#)); do
        case $1 in
            --help|-h) usage; MODE=help; return ;;
            --summary) MODE=summary; shift; continue ;;
            --non-interactive) NON_INTERACTIVE=1; shift; continue ;;
            --name|--mgmt-ip|--client-ip|--client-prefix|--interface|--ws-domain|--tcp-domain|--ws-path|--node-port|--email|--secret-file|--render)
                (($# >= 2)) && [[ -n $2 && $2 != --* ]] || die "$1 требует значение" ;;
            *) die "неизвестный параметр $1" ;;
        esac
        case $1 in
            --name) NAME=$2 ;; --mgmt-ip) MGMT_IP=$2 ;; --client-ip) CLIENT_IP=$2 ;;
            --client-prefix) CLIENT_PREFIX=$2 ;; --interface) IFACE=$2 ;;
            --ws-domain) WS_DOMAIN=$2 ;; --tcp-domain) TCP_DOMAIN=$2 ;;
            --ws-path) WS_PATH=$2 ;; --node-port) NODE_PORT=$2 ;; --email) EMAIL=$2 ;;
            --secret-file) SECRET_FILE=$2 ;;
            --render) RENDER_DIR=$2; MODE=render; NON_INTERACTIVE=1 ;;
        esac
        shift 2
    done
}

# Public settings are data, never sourced as shell code. Explicit flags win.
load_settings() {
    local key value
    while IFS='=' read -r key value; do
        case $key in
            NAME|MGMT_IP|CLIENT_IP|CLIENT_PREFIX|IFACE|WS_DOMAIN|TCP_DOMAIN|WS_PATH|NODE_PORT|EMAIL)
                if [[ -z ${!key} ]]; then printf -v "$key" '%s' "$value"; fi ;;
        esac
    done < "$1"
}

prompt() {
    local variable=$1 label=$2 default=${3:-} answer
    if ((NON_INTERACTIVE)); then
        [[ -n $default ]] || die "нужен параметр: $label"
        printf -v "$variable" '%s' "$default"
        return
    fi
    if ! { exec 3<>/dev/tty; } 2>/dev/null; then
        die "нет терминала; укажите параметры и --non-interactive"
    fi
    printf '%s%s: ' "$label" "${default:+ [$default]}" >&3
    IFS= read -r answer <&3 || die "ввод отменён"
    exec 3>&-
    printf -v "$variable" '%s' "${answer:-$default}"
    [[ -n ${!variable} ]] || die "$label не задан"
}

valid_ipv4() {
    local ip=$1 octet
    local -a octets
    [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do
        ((10#$octet <= 255)) || return 1
        [[ $octet == 0 || $octet != 0* ]] || return 1
    done
}

valid_domain() {
    local name=$1 label
    local -a labels
    ((${#name} <= 253)) && [[ $name == *.* && $name != *. ]] || return 1
    IFS=. read -r -a labels <<< "$name"
    for label in "${labels[@]}"; do
        ((${#label} <= 63)) && [[ $label =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || return 1
    done
}

# Return the exact interface/CIDR holding an address. No regexp matching of IPs.
address_info() {
    ip -o -4 addr show | awk -v target="$1" '{split($4, a, "/"); if (a[1] == target) {print $2, a[2]; exit}}'
}

collect_settings() {
    local suggested='' route='' field='' existing_iface='' existing_prefix=''
    local -a fields
    [[ -n $NAME ]] || prompt NAME 'Имя ноды в панели (например node01)'
    [[ $NAME =~ ^[a-z][a-z0-9-]{0,30}$ ]] || die 'имя: строчные латинские буквы, цифры и дефис'
    if [[ $MODE == install ]]; then
        route=$(ip -4 route get 1.1.1.1)
        read -r -a fields <<< "$route"
        for field in "${!fields[@]}"; do
            if [[ ${fields[$field]} == src ]]; then suggested=${fields[$((field+1))]}; break; fi
        done
    fi
    [[ -n $MGMT_IP ]] || prompt MGMT_IP 'IP A (панель / выход)' "$suggested"
    [[ -n $CLIENT_IP ]] || prompt CLIENT_IP 'IP B (клиентский вход)'
    if [[ $MODE == install ]]; then
        read -r existing_iface existing_prefix <<< "$(address_info "$MGMT_IP")"
        [[ -n $existing_iface ]] || die "IP A $MGMT_IP отсутствует на сервере"
        IFACE=${IFACE:-$existing_iface}
        [[ $IFACE == "$existing_iface" ]] || die 'интерфейс не совпадает с интерфейсом IP A'
        read -r existing_iface existing_prefix <<< "$(address_info "$CLIENT_IP")"
        if [[ -n $existing_iface ]]; then
            [[ $existing_iface == "$IFACE" ]] || die 'IP B находится на другом интерфейсе'
            CLIENT_PREFIX=${CLIENT_PREFIX:-$existing_prefix}
            [[ $CLIENT_PREFIX == "$existing_prefix" ]] || die "IP B уже настроен как /$existing_prefix"
        fi
    else
        IFACE=${IFACE:-eth0}
    fi
    [[ -n $CLIENT_PREFIX ]] || prompt CLIENT_PREFIX 'Префикс IP B по данным провайдера (например 24 или 32)'
    [[ -n $WS_DOMAIN ]] || prompt WS_DOMAIN 'Домен WebSocket (без https://)'
    [[ -n $TCP_DOMAIN ]] || prompt TCP_DOMAIN 'Домен TCP/TLS (без https://)'
    if [[ -z $WS_PATH ]]; then
        WS_PATH="/$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    fi
    NODE_PORT=${NODE_PORT:-2112}
    [[ -n $EMAIL ]] || prompt EMAIL "Email для сертификата Let's Encrypt"
}

validate_settings() {
    if ! valid_ipv4 "$MGMT_IP" || ! valid_ipv4 "$CLIENT_IP"; then die 'некорректный IPv4'; fi
    [[ $MGMT_IP != "$CLIENT_IP" ]] || die 'IP A и IP B должны отличаться'
    [[ $CLIENT_PREFIX =~ ^([1-9]|[12][0-9]|3[0-2])$ ]] || die 'префикс IP B: 1–32'
    [[ $IFACE =~ ^[a-zA-Z0-9_.:-]+$ ]] || die 'некорректное имя интерфейса'
    if ! valid_domain "$WS_DOMAIN" || ! valid_domain "$TCP_DOMAIN"; then die 'некорректный домен (только ASCII / punycode, без схемы URL)'; fi
    [[ $WS_DOMAIN != "$TCP_DOMAIN" ]] || die 'для WS и TCP/TLS нужны разные домены'
    [[ $WS_PATH =~ ^/[a-zA-Z0-9/_-]{1,160}$ ]] || die 'путь WS: / и латинские буквы, цифры, дефис, подчёркивание'
    if [[ ! $NODE_PORT =~ ^[1-9][0-9]{3,4}$ ]] || ((NODE_PORT < 1024 || NODE_PORT > 65535)); then die 'порт API: 1024–65535'; fi
    case $NODE_PORT in "$HTTP_PORT"|"$WS_PORT"|"$TCP_PORT") die 'порт API конфликтует с транспортом' ;; esac
    [[ $EMAIL == *@*.* && $EMAIL != *[$' \t\r\n']* ]] || die 'некорректный email'
}

settings() {
    local key
    for key in NAME MGMT_IP CLIENT_IP CLIENT_PREFIX IFACE WS_DOMAIN TCP_DOMAIN WS_PATH NODE_PORT EMAIL; do
        printf '%s=%s\n' "$key" "${!key}"
    done
}

render_main_nginx() {
    cat <<'NGINX'
user www-data;
worker_processes auto;
pid /run/nginx.pid;
error_log /var/log/nginx/error.log;
include /etc/nginx/modules-enabled/*.conf;
events { worker_connections 768; }
http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    sendfile on;
    tcp_nopush on;
    server_tokens off;
    gzip on;
    include /etc/nginx/conf.d/remna-node.conf;
}
NGINX
    if [[ $1 == tls ]]; then printf 'stream { include /etc/nginx/stream-conf.d/remna-node.conf; }\n'; fi
}

render_http() {
    cat <<EOF
server {
    listen $CLIENT_IP:80 default_server;
    server_name _;
    return 404;
}
server {
    listen $CLIENT_IP:80;
    server_name $WS_DOMAIN $TCP_DOMAIN;
    server_tokens off;
    access_log off;
    location ^~ /.well-known/acme-challenge/ { root /var/www/$NAME; }
    location / { return 301 https://$WS_DOMAIN\$request_uri; }
}
server {
    listen 127.0.0.1:$HTTP_PORT;
    server_name $WS_DOMAIN;
    server_tokens off;
    access_log off;
    root /var/www/$NAME;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy no-referrer always;
    location / { try_files \$uri \$uri/ =404; }
    location = $WS_PATH {
        if (\$http_upgrade !~* "^websocket\$") { return 404; }
        proxy_pass http://127.0.0.1:$WS_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header X-Forwarded-For "";
        proxy_set_header X-Real-IP "";
        proxy_buffering off;
        proxy_read_timeout 15m;
        proxy_send_timeout 15m;
    }
}
EOF
}

render_stream() {
    cat <<EOF
map \$ssl_server_name \$remna_backend {
    $TCP_DOMAIN 127.0.0.1:$TCP_PORT;
    default 127.0.0.1:$HTTP_PORT;
}
server {
    listen $CLIENT_IP:443 ssl;
    ssl_certificate /etc/letsencrypt/live/$WS_DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$WS_DOMAIN/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:RemnaTLS:10m;
    ssl_session_timeout 10m;
    ssl_session_tickets off;
    ssl_handshake_timeout 10s;
    proxy_connect_timeout 4s;
    proxy_timeout 15m;
    proxy_socket_keepalive on;
    proxy_pass \$remna_backend;
}
EOF
}

render_compose() {
    cat <<EOF
services:
  remnanode:
    image: $NODE_IMAGE
    container_name: remnanode
    restart: unless-stopped
    environment:
      NODE_PORT: "$NODE_PORT"
      SECRET_KEY: "\${SECRET_KEY:?Use the SECRET_KEY supplied by your Remnawave panel}"
    ports:
      - "$MGMT_IP:$NODE_PORT:$NODE_PORT/tcp"
      - "127.0.0.1:$WS_PORT:$WS_PORT/tcp"
      - "127.0.0.1:$TCP_PORT:$TCP_PORT/tcp"
    networks: [egress]
    logging:
      driver: local
      options:
        max-size: "10m"
        max-file: "3"
networks:
  egress:
    driver: bridge
    name: ${NAME}_exit
    driver_opts:
      com.docker.network.host_ipv4: "$MGMT_IP"
EOF
}

render_address_unit() {
    cat <<EOF
[Unit]
Description=Client address for $NAME
Wants=network-online.target
After=network-online.target
Before=nginx.service docker.service
[Service]
Type=oneshot
ExecStart=/usr/sbin/ip address replace $CLIENT_IP/$CLIENT_PREFIX dev $IFACE
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
}

render_profile() {
    cat <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [
    {
      "tag": "${NAME^^}-WS-TLS", "listen": "0.0.0.0", "port": $WS_PORT, "protocol": "vless",
      "settings": {"clients": [], "decryption": "none"},
      "streamSettings": {
        "network": "ws", "security": "none", "wsSettings": {"path": "$WS_PATH"},
        "sockopt": {"tcpNoDelay": true, "tcpKeepAliveIdle": 60, "tcpKeepAliveInterval": 15}
      },
      "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true}
    },
    {
      "tag": "${NAME^^}-TCP-TLS", "listen": "0.0.0.0", "port": $TCP_PORT, "protocol": "vless",
      "settings": {"clients": [], "decryption": "none"},
      "streamSettings": {
        "network": "raw", "security": "none",
        "sockopt": {"tcpNoDelay": true, "tcpKeepAliveIdle": 60, "tcpKeepAliveInterval": 15}
      },
      "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true}
    }
  ],
  "outbounds": [
    {"tag": "DIRECT", "protocol": "freedom", "settings": {"domainStrategy": "UseIPv4"}},
    {"tag": "BLOCK", "protocol": "blackhole", "settings": {}}
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {"type": "field", "ip": ["geoip:private"], "outboundTag": "BLOCK"},
      {"type": "field", "protocol": ["bittorrent"], "outboundTag": "BLOCK"},
      {"type": "field", "network": "tcp,udp", "port": "25,137-139,445,465,587,6881-6889,6969,11211,51413", "outboundTag": "BLOCK"},
      {"type": "field", "network": "tcp,udp", "outboundTag": "DIRECT"}
    ]
  }
}
EOF
}

render_summary() {
    cat <<EOF
## Параметры для Remnawave

Нода: $NAME  |  Address: $MGMT_IP  |  Node port: $NODE_PORT
Профиль: $STATE_DIR/xray-profile.json
SECRET_KEY хранится в $NODE_DIR/.env и в отчёт не выводится.

| Параметр | WebSocket | TCP/TLS |
|---|---|---|
| Inbound | ${NAME^^}-WS-TLS | ${NAME^^}-TCP-TLS |
| Address | $WS_DOMAIN | $TCP_DOMAIN |
| Port | 443 | 443 |
| Security | TLS | TLS |
| SNI | $WS_DOMAIN | $TCP_DOMAIN |
| Host | $WS_DOMAIN | Пусто |
| Path | $WS_PATH | Пусто |
| Fingerprint | firefox | firefox |
| ALPN | http/1.1 | Пусто |
| Flow | Пусто | Пусто |
| Allow insecure | Выкл. | Выкл. |
| Mux | Вкл. | Выкл. |

TLS завершается в nginx. В профиле Xray оба inbound имеют security=none,
порты $WS_PORT/$TCP_PORT и listen=0.0.0.0 ВНУТРИ контейнера.
Снаружи эти порты опубликованы только на 127.0.0.1.

Осталось вручную: импортировать профиль, создать ноду, выбрать её inbound,
создать два хоста по таблице и проверить соединение клиентом.
До этого пользовательский трафик и связь с панелью не подтверждены.
EOF
}

render_site() {
    cat <<'HTML'
<!doctype html>
<html lang="ru">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>Сайт в разработке</title>
<style>
body{margin:0;min-height:100svh;display:grid;place-items:center;background:#f6f3eb;color:#213e37;text-align:center}
main{padding:2rem 1rem}svg{width:min(65vw,18rem)}
h1{font:normal clamp(1.7rem,5vw,3rem) Georgia,serif;letter-spacing:-.03em;margin:1.75rem 0 0}
</style>
<main>
<svg viewBox="0 0 300 145" aria-hidden="true">
<circle cx="188" cy="67" r="44" fill="#da724e"/>
<path d="M8 121Q77 24 174 121Z" fill="#749888"/>
<path d="M104 121Q210 39 292 121Z" fill="#213e37"/>
<path d="M84 135H216" stroke="#749888" stroke-width="2"/>
</svg>
<h1>Сайт в разработке</h1>
</main>
</html>
HTML
}

render_all() {
    local target=$1
    mkdir -p -- "$target"
    chmod 700 "$target"
    render_main_nginx tls > "$target/nginx.conf"
    render_main_nginx http > "$target/nginx-http.conf"
    render_http > "$target/http.conf"
    render_stream > "$target/stream.conf"
    render_compose > "$target/compose.yaml"
    render_address_unit > "$target/remna-address.service"
    render_profile > "$target/xray-profile.json"
    render_summary > "$target/panel-summary.md"
    render_site > "$target/index.html"
    settings > "$target/settings.conf"
    cat > "$target/address-dependency.conf" <<'UNIT'
[Unit]
Requires=remna-address.service
After=remna-address.service
UNIT
    cat > "$target/renew-nginx" <<'HOOK'
#!/bin/sh
set -e
/usr/sbin/nginx -t
systemctl reload nginx
HOOK
}

check_clean_server() {
    local occupied
    if [[ -f $STATE_DIR/settings.conf ]]; then
        local key value
        while IFS='=' read -r key value; do
            case $key in
                NAME|MGMT_IP|CLIENT_IP|CLIENT_PREFIX|IFACE|WS_DOMAIN|TCP_DOMAIN|WS_PATH|NODE_PORT)
                    [[ ${!key} == "$value" ]] || die "повторный запуск меняет $key; миграция действующей ноды не выполняется автоматически" ;;
            esac
        done < "$STATE_DIR/settings.conf"
        return
    fi
    [[ ! -e /etc/nginx/nginx.conf && ! -e $NODE_DIR/compose.yaml && ! -e $NODE_DIR/docker-compose.yml && ! -e $NODE_DIR/.env ]] ||
        die 'на сервере уже есть nginx или remnanode; используйте новый сервер'
    if command -v docker >/dev/null && docker container inspect remnanode >/dev/null 2>&1; then
        die 'контейнер remnanode уже существует'
    fi
    occupied=$(ss -H -ltn "( sport = :80 or sport = :443 or sport = :$NODE_PORT or sport = :$HTTP_PORT or sport = :$WS_PORT or sport = :$TCP_PORT )")
    [[ -z $occupied ]] || die 'порт будущей ноды уже занят; существующие службы не останавливались'
}

write_secret_env() {
    local destination=$1 secret=$2
    [[ -n $secret && $secret != *[$'\r\n']* ]] || die 'SECRET_KEY должен быть непустой строкой из панели'
    # Dotenv single quotes prevent interpolation of $, # and whitespace.
    secret=${secret//\'/\\\'}
    printf "SECRET_KEY='%s'\n" "$secret" > "$destination"
    chmod 600 "$destination"
}

prepare_secret() {
    local secret
    [[ -n $SECRET_FILE || ! -s $NODE_DIR/.env ]] || return 0
    if [[ -n $SECRET_FILE ]]; then
        [[ -f $SECRET_FILE ]] || die 'файл SECRET_KEY не найден'
        secret=$(cat -- "$SECRET_FILE")
    else
        ((NON_INTERACTIVE == 0)) || die 'нужен --secret-file с ключом из панели'
        if ! { exec 3<>/dev/tty; } 2>/dev/null; then die 'нет терминала для скрытого ввода SECRET_KEY'; fi
        printf 'SECRET_KEY из docker-compose панели (ввод скрыт): ' >&3
        IFS= read -rs secret <&3 || die 'ввод ключа отменён'
        printf '\n' >&3
        exec 3>&-
    fi
    install -d -m 700 "$NODE_DIR"
    write_secret_env "$NODE_DIR/.env" "$secret"
    unset secret
}

check_dns() {
    local domain type records record
    for domain in "$WS_DOMAIN" "$TCP_DOMAIN"; do
        for type in A AAAA; do
            records=$(dig +time=3 +tries=1 +short "$domain" "$type")
            if [[ $type == A ]]; then
                local found=0
                while IFS= read -r record; do
                    valid_ipv4 "$record" || continue  # CNAME may precede the final A record.
                    [[ $record == "$CLIENT_IP" ]] || die "DNS $domain содержит A=$record, ожидался $CLIENT_IP"
                    found=1
                done <<< "$records"
                ((found)) || die "DNS $domain ещё не содержит A=$CLIENT_IP"
            elif [[ $records == *:* ]]; then
                die "DNS $domain содержит AAAA; этот IPv4-only стек требует удалить AAAA"
            fi
        done
    done
}

compose() { docker compose --project-name remna-node --project-directory "$NODE_DIR" --env-file "$NODE_DIR/.env" -f "$NODE_DIR/compose.yaml" "$@"; }

verify_install() {
    local observed state
    systemctl is-active --quiet nginx
    systemctl is-active --quiet remna-address.service
    systemctl is-active --quiet certbot.timer
    state=$(docker inspect --format '{{.State.Running}}' remnanode)
    [[ $state == true ]] || die 'remnanode не запущен'
    # This checks the container network, not the host's default route.
    observed=$(docker exec remnanode sh -c 'wget -q -T 10 -O - https://checkip.amazonaws.com')
    [[ $observed == "$MGMT_IP" ]] || die "egress контейнера: $observed; ожидался $MGMT_IP"
    curl --noproxy '*' --fail --silent --show-error --max-time 10 \
        --resolve "$WS_DOMAIN:443:$CLIENT_IP" "https://$WS_DOMAIN/" > "$WORK_DIR/site-response.html"
    cmp -s "$WORK_DIR/site-response.html" "/var/www/$NAME/index.html" || die 'HTTPS ответил не сайтом этой ноды'
    timeout 10 openssl s_client -connect "$CLIENT_IP:443" -servername "$TCP_DOMAIN" \
        -verify_hostname "$TCP_DOMAIN" -verify_return_error -CApath /etc/ssl/certs -brief \
        </dev/null > "$WORK_DIR/tcp-tls.log" 2>&1 || die 'проверка сертификата TCP/TLS не прошла'
    log "Проверено: nginx, TLS обоих доменов, remnanode running, egress=$observed"
}

install_node() {
    local ID='' VERSION_ID=''
    [[ $EUID -eq 0 ]] || die 'запустите от root'
    # shellcheck source=/dev/null
    . /etc/os-release
    [[ $ID == debian && $VERSION_ID == 13 && $(dpkg --print-architecture) == amd64 ]] || die 'нужен Debian 13 amd64'
    if ! command -v ip >/dev/null || ! command -v ss >/dev/null; then die 'нужен пакет iproute2'; fi
    exec 9>/run/remna-install.lock
    flock -n 9 || die 'другой экземпляр установщика уже работает'
    if [[ -f $STATE_DIR/settings.conf ]]; then load_settings "$STATE_DIR/settings.conf"; fi
    if ((NON_INTERACTIVE == 0)); then
        log 'Remnawave Node · nginx · Debian 13'
        printf '%s\n' 'Нужны два IPv4 и два домена с A-записями на IP B, без AAAA.' \
            "Оба домена попадут в публичные журналы сертификатов Let's Encrypt."
    fi
    collect_settings
    validate_settings
    check_clean_server

    WORK_DIR=$(mktemp -d)
    render_all "$WORK_DIR"
    # Save the identity before mutation so the same command can resume a failed install.
    install -d -m 700 "$STATE_DIR"
    install -m 600 "$WORK_DIR/settings.conf" "$STATE_DIR/settings.conf"
    prepare_secret
    PHASE=packages
    log 'Установка nginx + stream, Certbot и Docker Compose'
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y ca-certificates curl openssl dnsutils nginx libnginx-mod-stream certbot docker.io docker-compose
    docker compose version >/dev/null
    check_dns

    PHASE=network
    log 'Добавление постоянного IP B без смены gateway и IP A'
    install -m 644 "$WORK_DIR/remna-address.service" /etc/systemd/system/remna-address.service
    install -d -m 755 /etc/systemd/system/nginx.service.d /etc/systemd/system/docker.service.d
    install -m 644 "$WORK_DIR/address-dependency.conf" /etc/systemd/system/nginx.service.d/remna-address.conf
    install -m 644 "$WORK_DIR/address-dependency.conf" /etc/systemd/system/docker.service.d/remna-address.conf
    systemctl daemon-reload
    systemctl enable remna-address.service
    systemctl restart remna-address.service
    systemctl enable --now docker

    PHASE=nginx-http
    install -d -m 755 /etc/nginx/stream-conf.d "/var/www/$NAME/.well-known/acme-challenge"
    if [[ ! -f $STATE_DIR/original-nginx.conf ]]; then
        install -m 600 /etc/nginx/nginx.conf "$STATE_DIR/original-nginx.conf"
    fi
    install -m 644 "$WORK_DIR/http.conf" /etc/nginx/conf.d/remna-node.conf
    install -m 644 "$WORK_DIR/stream.conf" /etc/nginx/stream-conf.d/remna-node.conf
    install -m 644 "$WORK_DIR/index.html" "/var/www/$NAME/index.html"
    if [[ -s /etc/letsencrypt/live/$WS_DOMAIN/fullchain.pem ]]; then
        install -m 644 "$WORK_DIR/nginx.conf" /etc/nginx/nginx.conf
    else
        install -m 644 "$WORK_DIR/nginx-http.conf" /etc/nginx/nginx.conf
    fi
    nginx -t
    systemctl enable nginx
    # apt may have started nginx with the distro wildcard :80 socket. Restart to
    # release it before binding only IP B; a reload cannot reliably change that bind.
    systemctl restart nginx

    PHASE=certificate
    log 'Выпуск / проверка сертификата обоих доменов через HTTP-01'
    certbot certonly --webroot -w "/var/www/$NAME" --cert-name "$WS_DOMAIN" \
        --key-type ecdsa --agree-tos --non-interactive --keep-until-expiring \
        --email "$EMAIL" -d "$WS_DOMAIN" -d "$TCP_DOMAIN"
    install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy
    install -m 750 "$WORK_DIR/renew-nginx" /etc/letsencrypt/renewal-hooks/deploy/remna-nginx
    install -m 644 "$WORK_DIR/nginx.conf" /etc/nginx/nginx.conf
    nginx -t
    systemctl reload nginx
    systemctl enable --now certbot.timer

    PHASE=remnanode
    install -m 600 "$WORK_DIR/compose.yaml" "$NODE_DIR/compose.yaml"
    # Do not let an exported SECRET_KEY override the canonical saved dotenv value.
    unset SECRET_KEY
    compose config --quiet
    compose up -d --wait --wait-timeout 30
    PHASE=verification
    verify_install
    install -m 600 "$WORK_DIR/xray-profile.json" "$STATE_DIR/xray-profile.json"
    install -m 600 "$WORK_DIR/panel-summary.md" "$STATE_DIR/panel-summary.md"
    printf '\nСервер подготовлен. Добавление ноды в панель и проверка VLESS-клиентом — вручную.\n\n'
    cat "$STATE_DIR/panel-summary.md"
}

main() {
    parse_args "$@"
    case $MODE in
        help) return ;;
        summary)
            [[ -f $STATE_DIR/panel-summary.md ]] || die 'сохранённого отчёта успешной установки нет'
            cat "$STATE_DIR/panel-summary.md" ;;
        render)
            [[ ! -e $RENDER_DIR ]] || die '--render требует новую папку, чтобы не перезаписать файлы'
            collect_settings
            validate_settings
            render_all "$RENDER_DIR"
            printf 'Только конфиги, без установки: %s\n\n' "$RENDER_DIR"
            cat "$RENDER_DIR/panel-summary.md" ;;
        install) install_node ;;
    esac
}

if [[ ${BASH_SOURCE[0]:-$0} == "$0" ]]; then
    trap cleanup EXIT
    trap 'on_error "$LINENO"' ERR
    main "$@"
fi
