#!/usr/bin/env bash
# A process substitution is a one-shot pipe. Keep the actual downloaded body
# for the local command, never fetch a potentially different revision again.
if [[ ${BASH_SOURCE[0]:-$0} == "$0" && -p ${BASH_SOURCE[0]:-/dev/stdin} &&
      ${1:-} != --help && ${1:-} != -h ]]; then
    set -e
    umask 077
    script=$(mktemp)
    trap 'rm -f -- "$script"' EXIT
    { printf '#!/usr/bin/env bash\n'; cat "${BASH_SOURCE[0]:-/dev/stdin}"; } > "$script"
    grep -Fxq '# End of remna-install' "$script" || { echo 'Неполная загрузка установщика.' >&2; exit 1; }
    bash "$script" "$@"
    exit
fi
# Managed by remna-install: remnainstall
# Remnawave Node with optional nginx on Debian 12/13 or Ubuntu 22.04+ amd64.
set +x
set -Eeuo pipefail
umask 077

readonly STATE_DIR=/opt/remna-install
readonly NODE_DIR=/opt/remnanode
declare -a PORT_KEYS=(NODE_PORT HTTP_PORT WS_PORT TCP_PORT) SETTING_KEYS=() INBOUNDS=() LOCAL_INBOUNDS=()
# macOS ships Bash 3.2. Defer rejection until main so a streamed --help
# consumes the whole download instead of closing curl's pipe early.
if ((BASH_VERSINFO[0] >= 4)); then
    declare -A prior=()
    readonly -A PORT_DEFAULTS=([NODE_PORT]=2112 [HTTP_PORT]=18080 [WS_PORT]=27020 [TCP_PORT]=27021)
    readonly -A PORT_LABELS=(
        [NODE_PORT]='Порт API RemnaNode для подключения панели (IP A)'
        [HTTP_PORT]='Порт HTTP nginx (localhost)'
        [WS_PORT]='Порт WebSocket Xray (localhost)'
        [TCP_PORT]='Порт TCP Xray (localhost)'
    )
fi
readonly WS_UPSTREAM=/ws WS_TAG=SHARED-WS TCP_TAG=SHARED-TCP
readonly LOCAL_CONFIG=/etc/remna-xray LOCAL_OUTBOUNDS=90-outbounds-tail.json
readonly DNS_PRIMARY=8.8.8.8 DNS_SECONDARY=1.1.1.1
readonly INBOUND_RULE='Входы: host (сеть VPS), none (только API) или список 443/tcp,8443/udp,local:27020/tcp. Нужны уникальные пары порт/протокол (1–65535), без порта API и без 1080 при Psiphon.'
readonly NAME_RULE='Имя ноды: от 1 до 31 символа. Начните со строчной латинской буквы, далее допустимы a-z, 0-9 и дефис.'
readonly PORT_RULE='укажите отдельный свободный TCP-порт 1024–65535 без ведущих нулей. Для Psiphon оставьте 1080 свободным.'
NODE_IMAGE=remnawave/node@sha256:3d5fde656a36920f53c5c080f2dc821df8318f453803b07c4e5242752a549d69
NODE_VERSION='' PREVIOUS_IMAGE=''
LIMIT='' QUOTA='' PENALTY='' SHAPER_PORTS='' WHITELIST='' WHITELIST_ENTRY=''
readonly WHITELIST_FILE=$STATE_DIR/shaper-whitelist
readonly LOCAL_CLI=/usr/local/bin/remnainstall
readonly IP_MONITOR_UNIT=/etc/systemd/system/remna-ip-monitor.service
MONITOR_ACTION=status
readonly SHAPER_DIR=$STATE_DIR/shaper SHAPER_UNIT=/etc/systemd/system/remna-shaper.service
readonly COMPOSE_BINARY_URL=https://github.com/docker/compose/releases/download/v2.40.3/docker-compose-linux-x86_64
readonly COMPOSE_BINARY_SHA256=dba9d98e1ba5bfe11d88c99b9bd32fc4a0624a30fafe68eea34d61a3e42fd372
NETWORK_MODE='' NAME='' MGMT_IP='' CLIENT_IP='' CLIENT_PREFIX='' IFACE='' CLIENT_IFACE='' WS_DOMAIN='' TCP_DOMAIN='' WS_PATH='' EMAIL=''
NEW_MGMT_IP='' SECOND_IP='' SECOND_PREFIX=''
ROUTING='' CLIENT_GATEWAY='' ROUTE_BACKUP='' OVERRIDE_SOURCE=''
OS_CODENAME='' OS_NAME=''
NODE_PORT='' HTTP_PORT='' WS_PORT='' TCP_PORT=''
WS='' INBOUND_PORTS='' NEW_INBOUND_PORTS=''
SECRET_FILE='' RENDER_DIR='' WORK_DIR='' MODE=install NON_INTERACTIVE=0 PHASE=arguments
EDIT_INSTALL=0 shaper_moved_for_edit=0
WARP='' PSIPHON='' OPTIMIZE='' ZRAM='' XANMOD='' ONLY='' TUNED=0
WARP_PROFILE='' WARP_JSON='' SOCKS_GATEWAY='' REPLACE_PSIPHON=0
APT_READY=0
FAILED=()

# Presentation belongs to the terminal, never to rendered files or CLI data.
UI_TTY=0 UI_RESET='' UI_BOLD='' UI_MINT='' UI_AMBER='' UI_RED=''
OUTBOUND_STATE=saved SERVICES_VERIFIED=0
init_ui() {
    [[ -t 1 && ${TERM:-dumb} != dumb && $NON_INTERACTIVE == 0 ]] || return 0
    case $MODE in install|only|check|check-tcp|help) ;; *) return 0 ;; esac
    UI_TTY=1
    [[ -z ${NO_COLOR+x} ]] || return 0
    UI_RESET=$'\e[0m' UI_BOLD=$'\e[1m' UI_RED=$'\e[1;31m'
    local background=${COLORFGBG:-} mint='87;230;193' amber='255;162;97' cyan=79 orange=215
    if [[ ${background##*;} == 15 || ${background##*;} == 7 ]]; then
        mint='0;106;88' amber='167;65;11' cyan=29 orange=130
    fi
    case ${COLORTERM:-}:$TERM in
        truecolor:*|24bit:*|*:*direct*) UI_MINT=$'\e[38;2;'"${mint}m" UI_AMBER=$'\e[38;2;'"${amber}m" ;;
        *:*-256color*) UI_MINT=$'\e[38;5;'"${cyan}m" UI_AMBER=$'\e[38;5;'"${orange}m" ;;
        *) UI_MINT=$'\e[36m' UI_AMBER=$'\e[33m' ;;
    esac
}

terminal_width() {
    local width
    width=$(stty size 2>/dev/null </dev/tty) || width=${COLUMNS:-}
    width=${width##* }
    [[ $width =~ ^[1-9][0-9]{1,3}$ ]] || width=40
    printf '%s' "$width"
}

banner() {
    ((UI_TTY)) || return 0
    local left right
    if (($(terminal_width) >= 64)); then
        while IFS=: read -r left right; do
            printf '%s%s%s%s%s\n' "$UI_BOLD" "$left" "$UI_MINT" "$right" "$UI_RESET"
        done <<'LOGO'
                                 :    _           _        _ _
  _ __ ___ _ __ ___  _ __   __ _ :   (_)_ __  ___| |_ __ _| | |
 | '__/ _ \ '_ ` _ \| '_ \ / _` |:___| | '_ \/ __| __/ _` | | |
 | | |  __/ | | | | | | | | (_| |:___| | | | \__ \ || (_| | | |
 |_|  \___|_| |_| |_|_| |_|\__,_|:   |_|_| |_|___/\__\__,_|_|_|
LOGO
    else
        printf '  %s>_%s  %sremna%s-install%s\n' "$UI_MINT" "$UI_RESET" "$UI_BOLD" "$UI_MINT" "$UI_RESET"
    fi
    printf '%s\n' "${OS_NAME:+  $OS_NAME}"
}

section() {
    [[ $UI_TTY == 1 && -t 1 ]] || return 0
    printf '\n  %s::%s %s%s%s\n' "$UI_MINT" "$UI_RESET" "$UI_BOLD" "$1" "$UI_RESET"
}

wizard_header() {
    if ((UI_TTY)); then
        banner
        section 'Нода и сеть'
    elif ((NON_INTERACTIVE == 0)); then
        log "Remnawave Node · $OS_NAME"
    fi
}

status_line() {
    if ((UI_TTY)) && [[ -t 1 ]]; then
        printf '  %s%s%s %s\n' "$1" "$2" "$UI_RESET" "$3"
    else
        printf '\n==> %s\n' "$3"
    fi
}
log() { status_line "$UI_MINT" '->' "$*"; }
ok()  { status_line "$UI_MINT" '[OK]' "$*"; }

notice() {
    local label=$2
    if ((UI_TTY)) && [[ -t 2 ]]; then label="  $1$label$UI_RESET"; fi
    printf '%s %s\n' "$label" "$3" >&2
}
die() { notice "$UI_RED" 'Ошибка:' "$*"; exit 1; }
warn() { notice "$UI_AMBER" 'Внимание:' "$*"; }
cleanup() {
    if [[ -n $ROUTE_BACKUP ]]; then rollback_routing || :; fi
    if [[ -n $WORK_DIR ]]; then rm -rf -- "$WORK_DIR"; fi
}
on_error() {
    if [[ $- == *e* ]]; then notice "$UI_RED" 'Ошибка' "на этапе $PHASE, строка $1."; fi
}

usage() {
    cat <<'HELP'
Использование: bash install.sh [параметры] или remnainstall [параметры]
Без параметров: bash install.sh — мастер установки; remnainstall — меню ноды.
Повторная установка: remnainstall --install (прежние параметры) или --install --edit
(изменить параметры установленной ноды с подтверждением; меню 6 → 4).
На прежней установке: bash install.sh --only cli (добавить или обновить remnainstall).
Обновить сам remnainstall из main: меню 6 → 6 или remnainstall --only update-cli.
SECRET_KEY и ссылка VLESS видны при вводе. Не включайте их в скриншоты и записи терминала.

  --ws                   nginx, WS и TCP/TLS на 443 (по умолчанию)
  --no-ws                RemnaNode без nginx, Certbot, доменов и шаблона WS/TCP
  --inbound-ports LIST   с --no-ws: none (только API, по умолчанию), host или список:
                         443/tcp,8443/udp на клиентском IP, local:27020/tcp на 127.0.0.1.
                         host: Xray открывает порты прямо на VPS по listen профиля!
                         За Caddy нужен 127.0.0.1, для публичного входа — IP клиентов.
                         Без listen или с 0.0.0.0/:: вход доступен на всех адресах.
  --name NAME            имя ноды для панели, например node01
  --ip-mode MODE         схема сети: single — один IPv4 на всё, dual — IP A и IP B;
                         в --non-interactive без флага: dual при --client-ip, иначе single
  --mgmt-ip IP           IP A: панель и выход. По умолчанию локальный IPv4 SSH или src default route
  --client-ip IP         IP B для dual: клиентские порты; должен быть выделен провайдером.
                         Для single не нужен и должен совпадать с IP A, если указан
  --client-prefix N      маска IP B по данным провайдера; не угадывается.
                         В single префикс берётся по IP A на интерфейсе
  --interface eth0       интерфейс IP A; обычно определяется автоматически
                         IP B на другой карте должен быть уже назначен в ОС
  --override-source      с --only replace-ip --mgmt-ip: выбрать A как исходный IPv4 VPS
                         на одной карте. Меняется только src основного маршрута, не шлюз.
                         Нужны назначенный A, SSH через A или консоль и одна default route.
  --configure-routing    разрешить настройку маршрутов двух карт без вопроса (также second-ip/replace-ip)
  --client-gateway IP    шлюз второй карты, если он не указан провайдером в системе
  --ws-domain DOMAIN     домен WebSocket, A-запись на публичный IPv4 (IP B или единый в single)
  --tcp-domain DOMAIN    отдельный домен TCP/TLS, A-запись на тот же публичный IPv4
  --ws-path /PATH        внешний Path хоста WS; случайный по умолчанию, сохраняется
  --node-port PORT       API RemnaNode на IP A (2112)
  --http-port PORT       внутренний HTTP nginx на localhost (18080)
  --ws-port PORT         WebSocket Xray на localhost и в контейнере (27020)
  --tcp-port PORT        TCP Xray на localhost и в контейнере (27021)
                         четыре разных порта 1024–65535; 1080 несовместим с Psiphon
  --email EMAIL          email Let's Encrypt
  --secret-file PATH     файл с SECRET_KEY из панели (не hex-ключ собственного изготовления)
  --non-interactive      вместо вопросов завершаться при нехватке параметров
  --render DIR           только создать конфиги и таблицу в DIR, без root и сети
  --profile              вывести базовый JSON с сохранёнными портами или стандартной парой;
                         для другой пары укажите --ws-port и --tcp-port
  --summary              вывести сохранённую таблицу установленной ноды
  --check                диагностика API, портов, выходов и (с nginx) WS Upgrade и TLS
  --check-tcp            проверить TCP на старой или новой ноде без изменений;
                         вставьте ссылку vless:// по запросу или нажмите Enter для пропуска
  --help                 эта справка

Дополнения (в автоматическом режиме по умолчанию пропущены):
  --warp                 WireGuard в Xray; регистрация через wgcf означает принятие
                         https://www.cloudflare.com/application/terms/
  --warp-profile FILE    вместо регистрации использовать приватный файл формата wgcf
                         (при --render ключ хранится только в закрытом xray-local/)
  --psiphon              приватный SOCKS5, без HTTP и объёмных тестов скорости
  --psiphon-gateway IP   только --render: IPv4 шлюза bridge (host использует 127.0.0.1)
  --replace-psiphon      только --only psiphon: явно заменить даже чужой активный
                         psiphon-out после проверки локального SOCKS, не меняя WARP
  --optimize             BBR, буферы, очереди, лимиты и ротация журналов
  --limit DL/UL          Мбит/с на внешний IPv4 клиента, например 100/30. По умолчанию выключено.
                         Суммарно по клиентским портам, раздельно по направлениям.
  --quota MiB/SEC        с --limit: квота за окно в секундах, например 500/60
  --penalty Mbps/SEC     с --quota: сниженная скорость и длительность, например 10/120
                         Целые: скорость 1–100000, МиБ 1–1000000, секунды 1–86400.
  --shaper-ports LIST    внешние порты шейпера, например 443/tcp,443/udp, или auto.
                         Не открывает порты. С --limit или отдельно при активном шейпере.
  --whitelist ДЕЙСТВИЕ   только --only shaper: add IPv4[/N], remove IPv4[/N], list, clear.
                         Исключения из скорости и квот в обе стороны, не правила доступа.
  --node-version REF     с --only update: тег X.Y.Z или sha256:… образа remnawave/node вместо latest
  --zram                 дополнительно к оптимизации: ZRAM на небольших VPS
  --xanmod               XanMod LTS последним, без постоянного репозитория APT;
                         только для выпусков ОС, которые публикует XanMod
  --no-warp, --no-psiphon, --no-optimize, --no-zram, --no-xanmod
                         пропустить этап, уже установленные компоненты не удалять
  --only ЭТАП            на установленной ноде: profile, logs, warp, psiphon, optimize, xanmod,
                         ports, second-ip, replace-ip, sync-ip, routing, dns, shaper, update, rollback, cli, update-cli,
                         ip-monitor [status|watch|on|off] — IPv4 на картах A/B и исходящий src.
                         status: снимок (код 2 при расхождении); watch: следить до Enter/Ctrl+C;
                         on/off: включить/отключить фоновый монитор systemd. Не меняет сеть.
                         cli: установить локальную команду из этой копии, не меняя ноду
                         update-cli: проверить install.sh на GitHub и заменить команду с подтверждением
                         shaper: мастер или --limit DL/UL [--quota MiB/SEC --penalty Mbps/SEC];
                         --limit status — проверить, --limit off — снять ограничение
                         update: обновить только RemnaNode, rollback: вернуть прошлый образ;
                         смена образа прерывает подключения. Без вопросов: --non-interactive
                         ports: --inbound-ports host, none или полный список (только --no-ws);
                         смена сети или публикаций пересоздаёт ноду и прерывает соединения
                         psiphon: проверить SOCKS5 и исправить устаревший локальный выход
                         routing: настроить маршруты двух карт для сохранённых IP A и B
                         dns: проверить системный DNS, при поддержке закрепить 8.8.8.8 и 1.1.1.1
                         profile: переход на общий профиль + логи. Пересоздаёт ноду,
                         меняет проксирование WS; затем назначьте профиль в панели
                         logs: подключить /var/log/remnanode с ротацией журналов;
                         изменённый контейнер будет пересоздан с сохранением порта
                         second-ip: перевести single-установку на dual с новым IP B;
                         нужны --client-ip IP и (если IP ещё не настроен) --client-prefix N;
                         с nginx сначала направьте оба домена на IP B; с --no-ws
                         перенос опубликованных портов пересоздаёт контейнер
                         sync-ip: если нода уже перенесена, сверить A/B и обновить только
                         настройки и сводку с резервной копией. Нужен ответ в терминале.
                         replace-ip: --mgmt-ip IP для смены A (API и DIRECT) и/или
                         --client-ip IP [--client-prefix N] для смены B в dual.
                         Новый A должен быть назначен в ОС. Для смены src: --override-source. SSH
                         к новому A или через консоль. В single вместе с A меняется вход.
                         При смене A нода пересоздаётся. Если уже перенесена, будет предложен
                         sync-ip без перезапуска. Address в панели обновите вручную.
                         Смена только B прерывает соединения в host и при публичных портах Docker.
                         Старые адреса не удаляются. После смены входа обновите DNS.
                         (--only warp принимает те же условия, что --warp)

С nginx клиентские порты 80/443 фиксированы. Без него входы и TLS задаёт профиль панели.
Для общего профиля порты Xray должны совпадать на всех его нодах.
Режим и порты сохраняются. Повторный запуск не переключает --ws и --no-ws.
Правила для warp-out и psiphon-out (TCP) задаются в панели. Если выхода на VPS нет,
трафик по такому правилу блокируется. Каталог xray-local не передавайте в панель.
Установка и --only warp/psiphon заменяют заглушки в работающем Xray без перезапуска.
Если Xray ещё не запущен, выходы загрузятся с профилем. --check только проверяет их.
Перезагрузка — только по явному подтверждению в терминале.

Только новый Debian 12/13 или Ubuntu 22.04+ amd64 или повторный запуск этой установки.
В single один IPv4 обслуживает API, клиентские порты и выход DIRECT.
Существующая нода не перезаписывается. В режиме --no-ws чужой nginx не изменяется.
DNS: 8.8.8.8, резерв 1.1.1.1. Если менеджер DNS не поддерживается, проверяется текущий DNS.
SSH и правила доступа не меняются.
Без nginx на двух картах добавляется маркировка ответов Docker для маршрута через IP B.
Маршрутизация двух карт: основной шлюз остаётся у A, шлюз B переносится в отдельную таблицу.
HELP
}

set_mode() {
    [[ $MODE == install ]] || die 'выберите один режим: --render, --profile, --summary, --check, --check-tcp или --only'
    MODE=$1
}

parse_args() {
    local option enabled
    while (($#)); do
        case $1 in
            --help|-h) MODE=help; return ;;
            --summary|--check|--check-tcp|--profile) set_mode "${1#--}"; shift; continue ;;
            --non-interactive) NON_INTERACTIVE=1; shift; continue ;;
            --configure-routing) ROUTING=1; shift; continue ;;
            --override-source) OVERRIDE_SOURCE=1; shift; continue ;;
            --replace-psiphon) REPLACE_PSIPHON=1; shift; continue ;;
            --ws|--no-ws|--warp|--no-warp|--psiphon|--no-psiphon|--optimize|--no-optimize|--zram|--no-zram|--xanmod|--no-xanmod)
                option=${1#--}; enabled=1
                if [[ $option == no-* ]]; then option=${option#no-}; enabled=0; fi
                option=${option^^}
                [[ -z ${!option} ]] || die "повторный параметр $1"
                printf -v "$option" '%s' "$enabled"
                shift; continue ;;
            --whitelist)
                [[ -z $WHITELIST ]] || die 'повторный параметр --whitelist'
                WHITELIST=${2:-}
                case $WHITELIST in
                    add|remove)
                        [[ -n ${3:-} && $3 != --* ]] || die "--whitelist $WHITELIST требует IPv4 или CIDR"
                        WHITELIST_ENTRY=$3; shift 3 ;;
                    list|clear) shift 2 ;;
                    *) die '--whitelist: add IPv4[/N], remove IPv4[/N], list или clear' ;;
                esac
                continue ;;
            --limit|--quota|--penalty|--shaper-ports|--node-version)
                (($# >= 2)) && [[ -n $2 && $2 != --* ]] || die "$1 требует значение"
                option=${1#--}; option=${option/-/_}; option=${option^^}
                [[ -z ${!option} ]] || die "повторный параметр $1"
                printf -v "$option" '%s' "$2"
                shift 2; continue ;;
            --name|--ip-mode|--mgmt-ip|--client-ip|--client-prefix|--interface|--client-gateway|--ws-domain|--tcp-domain|--ws-path|--node-port|--http-port|--ws-port|--tcp-port|--inbound-ports|--email|--secret-file|--render|--only|--warp-profile|--psiphon-gateway)
                (($# >= 2)) && [[ -n $2 && $2 != --* ]] || die "$1 требует значение" ;;
            *) die "неизвестный параметр $1" ;;
        esac
        case $1 in
            --name) NAME=$2 ;; --ip-mode) NETWORK_MODE=$2 ;;
            --mgmt-ip) [[ -z $MGMT_IP ]] || die 'повторный параметр --mgmt-ip'; MGMT_IP=$2 ;;
            --client-ip) [[ -z $CLIENT_IP ]] || die 'повторный параметр --client-ip'; CLIENT_IP=$2 ;;
            --client-prefix) CLIENT_PREFIX=$2 ;; --interface) IFACE=$2 ;;
            --client-gateway) CLIENT_GATEWAY=$2 ;;
            --ws-domain) WS_DOMAIN=$2 ;; --tcp-domain) TCP_DOMAIN=$2 ;;
            --ws-path) WS_PATH=$2 ;; --email) EMAIL=$2 ;;
            --node-port|--http-port|--ws-port|--tcp-port)
                option=${1#--}; option=${option/-/_}; option=${option^^}
                [[ -z ${!option} ]] || die "повторный параметр $1"
                printf -v "$option" '%s' "$2" ;;
            --inbound-ports)
                [[ -z $INBOUND_PORTS ]] || die 'повторный параметр --inbound-ports'
                INBOUND_PORTS=$2 ;;
            --secret-file) SECRET_FILE=$2 ;;
            --render) set_mode render; RENDER_DIR=$2; NON_INTERACTIVE=1 ;;
            --warp-profile) WARP_PROFILE=$2 ;;
            --psiphon-gateway) SOCKS_GATEWAY=$2 ;;
            --only)
                set_mode only; ONLY=$2
                if [[ $ONLY == ip-monitor && -n ${3+x} && ${3:-} != --* ]]; then
                    MONITOR_ACTION=$3
                    case $MONITOR_ACTION in status|watch|on|off) ;; *) die 'ip-monitor: status, watch, on или off' ;; esac
                    shift
                fi ;;
        esac
        shift 2
    done
    [[ $REPLACE_PSIPHON == 0 || $ONLY == psiphon ]] || die '--replace-psiphon требует --only psiphon'
    if [[ -n $OVERRIDE_SOURCE ]]; then
        [[ $ONLY == replace-ip && -n $MGMT_IP && -z $ROUTING$CLIENT_GATEWAY ]] ||
            die '--override-source применяется с --only replace-ip --mgmt-ip без настройки второй карты'
    fi
    if [[ -n $NODE_VERSION ]]; then
        [[ $ONLY == update && $NODE_VERSION =~ ^([0-9]+\.[0-9]+\.[0-9]+|sha256:[0-9a-f]{64})$ ]] || die '--node-version: нужен тег X.Y.Z или digest sha256 с --only update'
    fi
    if [[ -n $WHITELIST ]]; then
        [[ $ONLY == shaper && -z $LIMIT$QUOTA$PENALTY$SHAPER_PORTS ]] || die '--whitelist используется отдельно с --only shaper'
    fi
    if [[ -n $LIMIT$QUOTA$PENALTY$SHAPER_PORTS ]]; then
        [[ $MODE == install || $MODE == render || $ONLY == shaper ]] || die 'параметры шейпера доступны при установке, --render или --only shaper'
        if [[ -n $LIMIT$QUOTA$PENALTY || $ONLY != shaper ]]; then valid_shaper || die "$SHAPER_RULE"; fi
    fi
    if [[ -n $ROUTING$CLIENT_GATEWAY ]]; then
        [[ $MODE == install || $ONLY == routing || $ONLY == second-ip || $ONLY == replace-ip ]] || die 'маршрутизация доступна при установке и с --only routing, second-ip или replace-ip'
        [[ -z $CLIENT_GATEWAY ]] || valid_node_ip "$CLIENT_GATEWAY" || die 'некорректный --client-gateway'
    fi
    if [[ $MODE != install && $MODE != render ]]; then
        [[ -z $WS ]] || die '--ws и --no-ws задаются только при установке или --render'
        if [[ $ONLY == ports ]]; then
            [[ -n $INBOUND_PORTS ]] || die '--only ports требует --inbound-ports LIST или --inbound-ports none'
            NEW_INBOUND_PORTS=$INBOUND_PORTS
            INBOUND_PORTS=''
        elif [[ -n $INBOUND_PORTS ]]; then
            die '--inbound-ports доступен при установке, с --render или --only ports'
        fi
        if [[ $ONLY == second-ip || $ONLY == replace-ip ]]; then
            [[ -z $NETWORK_MODE$NAME$IFACE$WS_DOMAIN$TCP_DOMAIN$WS_PATH$NODE_PORT$HTTP_PORT$WS_PORT$TCP_PORT$EMAIL$SECRET_FILE ]] ||
                die "--only $ONLY принимает только адреса и параметры маршрутизации"
            if [[ $ONLY == second-ip ]]; then
                [[ -z $MGMT_IP ]] || die '--only second-ip принимает только параметры IP B и маршрутизации'
                [[ -n $CLIENT_IP ]] || die '--only second-ip требует --client-ip IP B'
            else
                [[ -n $MGMT_IP$CLIENT_IP ]] || die '--only replace-ip требует --client-ip IP B и/или --mgmt-ip IP A'
                [[ -n $CLIENT_IP || -z $CLIENT_PREFIX$CLIENT_GATEWAY$ROUTING ]] || die 'Для параметров IP B нужен --client-ip.'
            fi
            NEW_MGMT_IP=$MGMT_IP SECOND_IP=$CLIENT_IP SECOND_PREFIX=$CLIENT_PREFIX
            MGMT_IP='' CLIENT_IP='' CLIENT_PREFIX=''
        else
            [[ -z $NETWORK_MODE$NAME$MGMT_IP$CLIENT_IP$CLIENT_PREFIX$IFACE$WS_DOMAIN$TCP_DOMAIN$WS_PATH$NODE_PORT$HTTP_PORT$EMAIL$SECRET_FILE &&
                ( $MODE == profile || -z $WS_PORT$TCP_PORT ) ]] ||
                die 'этот режим не принимает параметры установки ноды'
        fi
        [[ -z $WARP$PSIPHON$OPTIMIZE$XANMOD ]] || die 'не смешивайте режим обслуживания и выбор этапов'
        [[ -z $WARP_PROFILE || $ONLY == warp ]] || die '--warp-profile доступен с --only warp'
        [[ -z $ZRAM || $ONLY == optimize ]] || die '--zram доступен с --only optimize'
        if [[ $MODE == only ]]; then
            WARP=0 PSIPHON=0 OPTIMIZE=0 XANMOD=0
            case $ONLY in
                warp) WARP=1 ;; psiphon) PSIPHON=1 ;; optimize) OPTIMIZE=1 ;; xanmod) XANMOD=1 ;;
                routing) ROUTING=1 ;;
                update-cli|sync-ip) ((NON_INTERACTIVE == 0)) || die "--only $ONLY требует подтверждения в терминале" ;;
                logs|profile|ports|second-ip|replace-ip|ip-monitor|dns|shaper|update|rollback|cli) ;;
                *) die '--only: profile, logs, ports, warp, psiphon, optimize, xanmod, second-ip, replace-ip, sync-ip, ip-monitor, routing, dns, shaper, update, rollback, cli или update-cli' ;;
            esac
        fi
    fi
    if [[ -n $WARP_PROFILE ]]; then
        [[ $WARP != 0 && -s $WARP_PROFILE && -f $WARP_PROFILE ]] || die 'нужен непустой файл wgcf без --no-warp'
        WARP=1
    fi
    if [[ $ZRAM == 1 ]]; then
        [[ $OPTIMIZE != 0 ]] || die '--zram несовместим с --no-optimize'
        OPTIMIZE=1
    fi
    [[ -z $SOCKS_GATEWAY || $MODE == render ]] || die '--psiphon-gateway допустим только с --render'
    if [[ $MODE == render ]]; then
        [[ $XANMOD != 1 && $ZRAM != 1 && -z $SECRET_FILE ]] || die '--render не запускает системные этапы и не принимает SECRET_KEY'
        [[ $WARP != 1 || -n $WARP_PROFILE ]] || die 'для --render нужен --warp-profile FILE'
        if [[ $INBOUND_PORTS == host && $PSIPHON == 1 ]]; then SOCKS_GATEWAY=${SOCKS_GATEWAY:-127.0.0.1}; fi
        [[ $PSIPHON != 1 || -n $SOCKS_GATEWAY ]] || die 'для --render с Docker bridge нужен --psiphon-gateway IP'
        [[ $PSIPHON != 0 || -z $SOCKS_GATEWAY ]] || die '--no-psiphon несовместим с --psiphon-gateway'
        TUNED=${OPTIMIZE:-0}
    fi
}

# The two layouts have different required fields. A missing WS key is the
# original nginx layout, not permission to change an existing installation.
set_layout() {
    [[ $1 == 0 || $1 == 1 ]] || die 'некорректный режим WS в settings.conf'
    [[ -z $WS || $WS == "$1" ]] || die 'нельзя менять --ws/--no-ws на установленной ноде'
    WS=$1
    SETTING_KEYS=(WS NETWORK_MODE NAME MGMT_IP CLIENT_IP CLIENT_PREFIX IFACE CLIENT_IFACE)
    if ((WS)); then
        [[ -z $INBOUND_PORTS ]] || die '--inbound-ports требует режима --no-ws'
        SETTING_KEYS+=(WS_DOMAIN TCP_DOMAIN WS_PATH "${PORT_KEYS[@]}" EMAIL)
    else
        [[ -z $WS_DOMAIN$TCP_DOMAIN$WS_PATH$EMAIL$HTTP_PORT$WS_PORT$TCP_PORT ]] ||
            die 'с --no-ws не нужны домены, Path, email и порты nginx/WS/TCP. Используйте --inbound-ports.'
        PORT_KEYS=(NODE_PORT)
        SETTING_KEYS+=(NODE_PORT INBOUND_PORTS)
    fi
}

# Public settings are data, never sourced as shell code. Only email may change in place.
load_settings() {
    local key value
    local -A saved=()
    [[ -f $1 && ! -L $1 ]] || die 'нужен обычный файл settings.conf'
    while IFS='=' read -r key value || [[ -n $key ]]; do
        [[ $key =~ ^[A-Z_]+$ && -n $value ]] || die 'повреждён settings.conf: ожидалось КЛЮЧ=значение'
        [[ -z ${saved[$key]+x} ]] || die "повтор $key в settings.conf"
        saved[$key]=$value
    done < "$1"
    if [[ -z ${saved[WS]+x} ]]; then
        saved[WS]=1
        # Legacy installs used dual, one NIC and only stored NODE_PORT.
        saved[NETWORK_MODE]=${saved[NETWORK_MODE]:-dual}
        saved[CLIENT_IFACE]=${saved[CLIENT_IFACE]:-${saved[IFACE]:-}}
        if [[ -z ${saved[HTTP_PORT]+x}${saved[WS_PORT]+x}${saved[TCP_PORT]+x} ]]; then
            for key in HTTP_PORT WS_PORT TCP_PORT; do saved[$key]=${PORT_DEFAULTS[$key]}; done
        fi
    fi
    set_layout "${saved[WS]}"
    for key in "${SETTING_KEYS[@]}"; do
        [[ -n ${saved[$key]+x} ]] || die "нет $key в settings.conf; восстановите параметры ноды"
        if [[ -z ${!key} ]]; then
            printf -v "$key" '%s' "${saved[$key]}"
        elif [[ $key != EMAIL && ${!key} != "${saved[$key]}" ]]; then
            die "повторный запуск меняет $key; миграция действующей ноды не выполняется автоматически"
        fi
    done
    ((${#saved[@]} == ${#SETTING_KEYS[@]})) || die 'неизвестный параметр в settings.conf'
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
    # Pasted values can contain non-breaking spaces, zero-width spaces or a BOM.
    # Only trim the edges of public answers. SECRET_KEY has a separate reader.
    local LC_ALL=C.UTF-8
    local padding=$'\xc2\xa0\xe2\x80\xaf\xe2\x80\x8b\xef\xbb\xbf'
    if ((UI_TTY)); then label="  $UI_MINT?$UI_RESET $label"; fi
    while :; do
        printf '%s%s: ' "$label" "${default:+ ${UI_AMBER}[$default]$UI_RESET}" >&3
        IFS= read -r answer <&3 || die 'ввод отменён'
        answer=${answer#"${answer%%[![:space:]"$padding"]*}"}
        answer=${answer%"${answer##*[![:space:]"$padding"]}"}
        answer=${answer:-$default}
        if [[ -z $answer ]]; then warn 'Введите значение.'; continue; fi
        case $variable in
            WS_DOMAIN|TCP_DOMAIN)
                answer=${answer,,}
                if ! valid_domain "$answer"; then warn 'Введите домен без схемы URL и пути.'; continue; fi
                if [[ ( $variable == WS_DOMAIN && $answer == "$TCP_DOMAIN" ) ||
                      ( $variable == TCP_DOMAIN && $answer == "$WS_DOMAIN" ) ]]; then
                    warn 'Для WS и TCP/TLS нужны разные домены.'
                    continue
                fi ;;
            NETWORK_MODE)
                answer=${answer,,}
                case $answer in
                    1|single|один) answer=single ;;
                    2|dual|два) answer=dual ;;
                    *) warn 'Введите 1 (один IPv4) или 2 (два IPv4).'; continue ;;
                esac ;;
            MGMT_IP|CLIENT_IP)
                if ! valid_node_ip "$answer"; then warn 'Введите IPv4 сервера.'; continue; fi
                if [[ $variable == CLIENT_IP && $NETWORK_MODE != single && $answer == "$MGMT_IP" ]]; then warn 'IP A и IP B должны отличаться.'; continue; fi ;;
            CLIENT_PREFIX)
                if [[ ! $answer =~ ^([1-9]|[12][0-9]|3[0-2])$ ]]; then warn 'Введите префикс 1–32.'; continue; fi ;;
            EMAIL)
                if ! valid_email "$answer"; then warn 'Введите корректный email.'; continue; fi ;;
        esac
        break
    done
    exec 3>&-
    printf -v "$variable" '%s' "$answer"
}

choose() {
    local flag=$1 question=$2 default=$3 choice
    [[ -z ${!flag} ]] || return 0
    if ((NON_INTERACTIVE)); then printf -v "$flag" 0; return; fi
    while :; do
        prompt choice "$question" "$default"
        case ${choice,,} in
            y|yes|д|да) printf -v "$flag" 1; return ;;
            n|no|н|нет) printf -v "$flag" 0; return ;;
            *) warn 'Ответьте да или нет.' ;;
        esac
    done
}

select_components() {
    if (( ! UI_TTY )); then
        log 'Дополнительные компоненты'
    elif [[ $MODE == install ]]; then
        section 'Дополнительные компоненты'
    fi
    if [[ -n $WARP_JSON ]]; then WARP=${WARP:-0}; fi
    if [[ -n $SOCKS_GATEWAY ]]; then PSIPHON=${PSIPHON:-0}; fi
    local terms=https://www.cloudflare.com/application/terms/
    if ((UI_TTY)) && [[ -z $WARP ]]; then
        printf '    %s\n' "$terms"
        terms=''
    fi
    choose WARP "Подключить WARP и принять условия Cloudflare${terms:+ ($terms)}?" нет
    if [[ -n $WARP_JSON && $WARP == 0 && $MODE == install ]]; then
        log 'Сохранённый выход WARP остаётся в локальной конфигурации.'
    fi
    if [[ -z $PSIPHON ]] && port_selected 1080; then
        warn 'Порт 1080 уже выбран для ноды, поэтому установка Psiphon недоступна.'
        PSIPHON=0
    fi
    choose PSIPHON 'Установить Psiphon (SOCKS5, нужен /dev/net/tun)?' да
    choose OPTIMIZE 'Оптимизировать сеть, лимиты и журналы?' да
    if [[ $MODE == install && -z $LIMIT && ! -e $SHAPER_DIR ]]; then
        local enabled=''
        choose enabled 'Ограничить скорость на внешний IPv4 клиента? За NAT лимит общий' нет
        if ((enabled)); then prompt_shaper; fi
    fi
    if ((OPTIMIZE)) && awk '/^MemTotal:/ {exit ($2 > 2097152)}' /proc/meminfo; then
        choose ZRAM 'Включить сжатый swap ZRAM, если нет другого swap?' нет
    fi
    ZRAM=${ZRAM:-0}
    if [[ $OPTIMIZE == 1 && $TUNED == 0 && -s $STATE_DIR/panel-summary.md ]]; then
        warn 'Применение новых лимитов пересоздаст контейнер RemnaNode и прервёт активные соединения.'
    fi
}

readonly SHAPER_RULE='Нужен --limit DL/UL в Мбит/с (1–100000). Для динамики укажите вместе --quota МиБ/секунды и --penalty Мбит/с/секунды ниже обеих скоростей. МиБ: 1–1000000, секунды: 1–86400.'

valid_shaper() {
    if [[ $ONLY == shaper && ( $LIMIT == off || $LIMIT == status ) ]]; then
        [[ -z $QUOTA$PENALTY$SHAPER_PORTS ]]; return
    fi
    local pair='^[1-9][0-9]{0,6}/[1-9][0-9]{0,5}$'
    [[ $LIMIT =~ $pair ]] && (( ${LIMIT%/*} <= 100000 && ${LIMIT#*/} <= 100000 )) || return 1
    [[ -n $QUOTA$PENALTY ]] || return 0
    [[ $QUOTA =~ $pair && $PENALTY =~ $pair ]] &&
        (( ${QUOTA%/*} <= 1000000 && ${QUOTA#*/} <= 86400 && ${PENALTY#*/} <= 86400 &&
           ${PENALTY%/*} < ${LIMIT%/*} && ${PENALTY%/*} < ${LIMIT#*/} ))
}

prompt_shaper_ports() {
    local fallback=auto
    if [[ -f $SHAPER_DIR/ports ]]; then fallback=$(<"$SHAPER_DIR/ports"); fi
    if ((!WS && !${#INBOUNDS[@]})) && [[ $fallback == auto ]]; then fallback=''; fi
    log 'Для Caddy укажите внешний порт, например 443/tcp. Учитывается весь трафик на нём, включая сайт.'
    while :; do
        prompt SHAPER_PORTS 'Внешние порты (443/tcp,443/udp или auto)' "$fallback"
        resolve_shaper_ports && return 0
        warn "$SHAPER_PORT_RULE"
    done
}

prompt_shaper() {
    local dynamic='' action='' confirm=''
    log 'Скорость на внешний IPv4, не на UUID. За NAT или CDN лимит и исключения общие.'
    if [[ $ONLY == shaper ]]; then
        menu_items 'Состояние' 'Изменить лимит и квоту' 'Внешние порты шейпера' \
            'Белый список: показать' 'Добавить IP или подсеть' 'Удалить IP или подсеть' \
            'Очистить белый список' 'Отключить шейпер'
        prompt action 'Действие (0 — назад)' 1
        case $action in
            0) return ;;
            1|status) LIMIT=status; return ;;
            2) ;;
            3) prompt_shaper_ports; return ;;
            4) WHITELIST=list; return ;;
            5|6)
                if [[ $action == 5 ]]; then WHITELIST=add; else WHITELIST=remove; fi
                prompt WHITELIST_ENTRY 'IPv4 или адрес сети с префиксом, например 192.0.2.0/24'; return ;;
            7) choose confirm 'Снять все исключения?' нет; if ((confirm)); then WHITELIST=clear; fi; return ;;
            8|off) choose confirm 'Снять лимиты и отключить автозапуск?' нет; if ((confirm)); then LIMIT=off; fi; return ;;
            *) die 'Выберите действие из списка.' ;;
        esac
    fi
    while :; do
        QUOTA='' PENALTY='' dynamic=''
        prompt LIMIT 'Скачивание/отдача, Мбит/с на IP' 100/30
        if [[ $LIMIT == status || $LIMIT == off ]] || ! valid_shaper; then warn "$SHAPER_RULE"; continue; fi
        choose dynamic 'Временно снижать скорость после превышения квоты?' нет
        if ((dynamic)); then
            prompt QUOTA 'Квота: МиБ/секунды, отдельно на каждое направление' 500/60
            prompt PENALTY 'Сниженная скорость/длительность в секундах (например 10/120)'
        fi
        if valid_shaper; then break; fi
        warn "$SHAPER_RULE"
    done
    prompt_shaper_ports
}

valid_node_name() {
    local LC_ALL=C
    [[ $1 =~ ^[a-z][a-z0-9-]{0,30}$ ]]
}

port_selected() {
    local key binding
    for binding in "${INBOUNDS[@]}" "${LOCAL_INBOUNDS[@]}"; do
        if [[ ${binding%/*} == "$1" ]]; then return 0; fi
    done
    for key in "${PORT_KEYS[@]}"; do
        if [[ $key != "${2:-}" && ${!key} == "$1" ]]; then return 0; fi
    done
    return 1
}

valid_port() {
    local key=$1 value=${!1}
    [[ $value =~ ^[1-9][0-9]{3,4}$ ]] && ((value >= 1024 && value <= 65535)) &&
        [[ $value != 1080 || ( $PSIPHON != 1 && -z $SOCKS_GATEWAY ) ]] &&
        ! port_selected "$value" "$key"
}

validate_ports() {
    local key
    for key in "$@"; do
        valid_port "$key" || die "${PORT_LABELS[$key]}: $PORT_RULE"
    done
}

parse_bindings() {
    local list=$1 item binding port
    local -n public_bindings=$2
    local -a items
    local -A seen=()
    [[ -n $list && $list != *, && $list != *$'\n'* ]] || return 1
    IFS=, read -r -a items <<< "$list"
    for item in "${items[@]}"; do
        binding=$item
        if [[ $2 == INBOUNDS ]]; then binding=${item#local:}; fi
        [[ $binding =~ ^([1-9][0-9]{0,4})/(tcp|udp)$ ]] || return 1
        port=${BASH_REMATCH[1]}
        ((port <= 65535)) && [[ $port != "$NODE_PORT" && -z ${seen[$binding]+x} ]] || return 1
        [[ $port != 1080 || ( $PSIPHON != 1 && -z $SOCKS_GATEWAY ) ]] || return 1
        seen[$binding]=1
        if [[ $binding == "$item" ]]; then public_bindings+=("$binding"); else LOCAL_INBOUNDS+=("$binding"); fi
    done
}

parse_inbounds() {
    INBOUNDS=() LOCAL_INBOUNDS=()
    [[ $INBOUND_PORTS == none || $INBOUND_PORTS == host ]] || parse_bindings "$INBOUND_PORTS" INBOUNDS
}

readonly SHAPER_PORT_RULE='Укажите --shaper-ports 443/tcp или список уникальных пар порт/tcp,порт/udp (1–65535), без local:, API и 1080 при Psiphon. Для auto нужен nginx или публичные входы Docker.'
declare -a SHAPED=()
resolve_shaper_ports() {
    SHAPED=()
    if [[ ${SHAPER_PORTS:-auto} != auto ]]; then
        parse_bindings "$SHAPER_PORTS" SHAPED
    elif ((WS)); then
        SHAPED=(443/tcp)
    else
        SHAPED=("${INBOUNDS[@]}")
        ((${#SHAPED[@]}))
    fi
}

collect_ports() {
    local key occupied
    if ((WS && NON_INTERACTIVE == 0)) && [[ -z $WS_PORT || -z $TCP_PORT ]]; then
        log 'Для общего профиля используйте одну пару WS/TCP на всех нодах.'
    fi
    for key in "${PORT_KEYS[@]}"; do
        [[ -z ${!key} ]] || continue
        while :; do
            prompt "$key" "${PORT_LABELS[$key]}" "${prior[$key]:-${PORT_DEFAULTS[$key]}}"
            if ((NON_INTERACTIVE)); then break; fi
            if ! valid_port "$key"; then warn "${PORT_LABELS[$key]}: $PORT_RULE"; continue; fi
            if ((EDIT_INSTALL)) && [[ ${!key} == "${prior[$key]}" ]]; then break; fi
            occupied=$(ss -H -ltn "sport = :${!key}") || die 'не удалось проверить занятые порты'
            [[ -n $occupied ]] || break
            warn "TCP-порт ${!key} уже занят. Выберите другой порт."
        done
    done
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

valid_node_ip() {
    valid_ipv4 "$1" && [[ $1 != 0.* && $1 != 127.* && ${1%%.*} -lt 224 ]]
}

valid_email() {
    local domain=${1#*@}
    [[ $1 =~ ^[^@,[:space:][:cntrl:]]+@[^@]+$ && $1 != -* ]] && valid_domain "${domain,,}"
}

valid_domain() {
    local name=$1 label LC_ALL=C
    local -a labels
    # read stops at the first newline. Validate the entire value before splitting.
    ((${#name} <= 253)) && [[ $name =~ ^[a-z0-9.-]+$ && $name == *.* && ${name##*.} == *[a-z]* ]] || return 1
    IFS=. read -r -a labels <<< "$name"
    for label in "${labels[@]}"; do
        ((${#label} <= 63)) && [[ $label =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || return 1
    done
}

# A keeps its main default. B's source rule precedes the destination rule
# keeping host and forwarded traffic to B's prefix on the management path.
routing_plan() {
    python3 -I - "$1" "$IFACE" "$MGMT_IP" "$CLIENT_IFACE" "$CLIENT_IP/$CLIENT_PREFIX" "$CLIENT_GATEWAY" "$ROUTE_BACKUP" "${2:-}" <<'PY'
import ipaddress, json, re, shlex, shutil, subprocess, sys
from pathlib import Path

mode, a, addr, b, client, explicit, backup, previous = sys.argv[1:]
work = Path(backup)
B = ipaddress.IPv4Interface(client)
old = ipaddress.IPv4Interface(previous) if previous else None

def require(ok, message):
    if not ok:
        sys.exit('Маршрутизация: ' + message)

def ip(*args):
    return json.loads(subprocess.check_output(['ip', '-j', '-4', *args]))

links = ip('addr', 'show')
def assigned(dev, local):
    entries = [(link['ifname'], i['prefixlen']) for link in links for i in link['addr_info'] if i['local'] == local]
    require(len(entries) == 1 and entries[0][0] == dev, f'проверьте адрес {local} на {dev}: нужна ровно одна привязка')
    return ipaddress.IPv4Interface(f'{local}/{entries[0][1]}')

A = assigned(a, addr)
require(assigned(b, str(B.ip)) == B, f'проверьте префикс {B} на {b}')
shared = A.network == B.network
peer_needed = B.network.prefixlen < 32
defaults = ip('route', 'show', 'default')
primary = [r for r in defaults if r.get('dev') == a]
secondary = [r for r in defaults if r.get('dev') == b]
require(len(primary) == 1 and len(secondary) <= 1 and len(defaults) == 1 + len(secondary),
        f'ожидался один основной шлюз на {a} и не более одного на {b}')
if mode == 'check':
    require(not secondary, f'лишний default через {b}')
    targets = ['1.1.1.1', '8.8.8.8']
    local_ips = {i['local'] for link in links for i in link['addr_info']}
    peer = next((x for x in B.network.hosts() if str(x) not in local_ips), None)
    if peer is not None:
        targets.append(str(peer))
    for target in targets:
        if target in (addr, str(B.ip)):
            continue
        try:
            normal = ip('route', 'get', target)[0]
            management = ip('route', 'get', target, 'from', addr)[0]
            reply = ip('route', 'get', target, 'from', str(B.ip))[0]
        except subprocess.CalledProcessError:
            sys.exit(f'Маршрутизация: нет маршрута к {target}')
        require(normal.get('dev') == management.get('dev') == a and normal.get('prefsrc') == addr,
                f'выход к {target} не через {A.ip} на {a}')
        require(reply.get('dev') == b, f'ответы с {B.ip} к {target} идут не через {b}')
        if explicit and ipaddress.IPv4Address(target) not in B.network:
            require(reply.get('gateway') == explicit, 'активный шлюз IP B отличается от указанного')
    print(f'Маршруты: выход {A.ip} ({a}), ответы {B.ip} ({b})')
    sys.exit(0)

require(shared or not A.network.overlaps(B.network), 'пересекающиеся подсети с разными префиксами требуют ручной настройки')
require(not secondary or secondary[0].get('protocol') in (None, 'boot', 'static'), 'динамический шлюз B: настройте маршруты в ОС')
require(not secondary or secondary[0].get('gateway'), 'нет IPv4 шлюза B')
require(not secondary or set(secondary[0]) <= {'dst','gateway','dev','protocol','prefsrc','metric','flags'} and
        not set(secondary[0].get('flags',[])) - {'onlink'}, 'нестандартный маршрут B, настройте маршруты вручную')
# Only migrate a policy we installed and can still identify exactly on disk
# and in the kernel. A provider's working policy needs no changes here.
reserved = {'1058', '1050'} if peer_needed or (old and old.network.prefixlen < 32) else {'1058'}
rules = ip('rule', 'show')
routes_live = ip('route', 'show', 'table', 'all')
def managed_config(path):
    if path.is_symlink():
        return False
    current = path.read_bytes()
    for saved in work.parent.glob('routing-*/confirmed'):
        staged = saved.parent/'stage'/path.relative_to('/')
        if staged.is_file() and staged.read_bytes() == current:
            return True
    return False

if old:
    default = [r for r in routes_live if str(r.get('table')) == '1058' and r.get('dst') == 'default' and r.get('dev') == b]
    require(len(default) == 1 and default[0].get('gateway'), 'нужен действующий управляемый шлюз B в таблице 1058')
    old_gateway = default[0]['gateway']
    if not explicit and not secondary:
        require(old.network == B.network or ipaddress.IPv4Address(old_gateway) in B.network,
                'для нового адреса вне прежней подсети подтвердите шлюз через --client-gateway')
        explicit = old_gateway
else:
    for rule in rules:
        require(rule.get('priority') not in ({1058, 1060} if peer_needed else {1058}) and str(rule.get('table')) not in reserved,
                'нужные приоритеты или таблицы уже заняты, проверьте ip -4 rule')
    for r in routes_live:
        require(str(r.get('table')) not in reserved, 'таблица маршрутов занята')
for f in [Path('/etc/iproute2/rt_tables'), Path('/usr/lib/iproute2/rt_tables'), *Path('/etc/iproute2/rt_tables.d').glob('*.conf')]:
    if f.is_file():
        require(not any(line.split()[0] in reserved for line in f.read_text().splitlines() if line.strip()), f'номер таблицы занят в {f}')

# Construct the same plan for the old and new address. Only their difference
# may be applied, so the management default and shared routes stay in place.
def plan(address, gateway):
    result, cards = [], {}
    prefix = address.network
    for dev, table, priority, selector, target in [(b, 1058, 1058, 'from', str(address.ip)+'/32'),
                                                   (a, 1050, 1060, 'to', str(prefix))]:
        if dev == a and prefix.prefixlen == 32:
            continue
        routes = []
        if prefix.prefixlen < 32:
            if dev == a and A.network != prefix:
                require(primary[0].get('gateway'), 'нужен шлюз IP A для разных подсетей')
                routes.append({'to':target, 'via':primary[0]['gateway'], 'on-link':True, 'table':table})
            else:
                routes.append({'to':str(prefix), 'scope':'link', 'table':table})
        if dev == b:
            routes.append({'to':'default', 'via':str(gateway), 'on-link':True, 'table':table})
        for route in routes:
            spec = [route['to'], 'dev', dev, 'table', str(table)]
            spec += ['via',route['via'],'onlink'] if 'via' in route else ['scope','link']
            result.append(('route',spec))
        result.append(('rule',['priority',str(priority),selector,target,'lookup',str(table)]))
        cards[dev] = (routes, [{selector:target, 'table':table, 'priority':priority}])
    return result, cards

def ifup_block(address, items):
    lines = [f'iface {b} inet manual', f'    pre-up ip link set dev {b} up', f'    up ip -4 address replace {address} brd + dev {b}']
    for kind, args in items:
        if kind == 'route':
            lines.append('    up ip -4 route replace '+' '.join(args))
        else:
            lines.append(f"    up ip -4 rule show priority {args[1]} | grep -Eq 'lookup {args[-1]}[[:space:]]*$' || ip -4 rule add "+' '.join(args))
    for kind, args in reversed(items):
        lines.append(f'    down ip -4 {kind} del '+ ' '.join(args)+' || true')
    lines.append(f'    down ip -4 address del {address} dev {b} || true')
    return '\n'.join(lines)

prior = []
if old:
    prior, old_cards = plan(old, old_gateway)
    active_rules = []
    for r in rules:
        if r.get('priority') == 1059 and r.get('fwmark') in ('0x524d4e41', 0x524d4e41):
            continue  # checked separately by the managed Docker reply policy
        if r.get('priority') not in (1058,1060) and str(r.get('table')) not in reserved:
            continue
        selector = 'to' if 'dst' in r else 'from'
        target = r.get('dst', r.get('src'))
        length = 'dstlen' if selector == 'to' else 'srclen'
        require(set(r) <= {'priority','src','dst','table','protocol','flags',length} and not r.get('flags') and
                target not in (None, 'all') and (selector != 'to' or r.get('src','all') == 'all'), 'нестандартное правило IP B')
        if length in r:
            target = f'{target}/{r[length]}'
        active_rules.append(('rule',['priority',str(r['priority']),selector,str(ipaddress.IPv4Network(target)), 'lookup',str(r.get('table'))]))
    for r in routes_live:
        if str(r.get('table')) not in reserved:
            continue
        require(set(r) <= {'dst','table','gateway','dev','scope','protocol','flags'} and not set(r.get('flags',[])) - {'onlink'},
                'нестандартный маршрут в таблице B')
        spec = [r['dst'],'dev',r['dev'],'table',str(r['table'])]
        spec += ['via',r['gateway'],'onlink'] if 'gateway' in r else ['scope',r.get('scope')]
        active_rules.append(('route',spec))
    require(sorted(active_rules) == sorted(prior), 'действующие таблицы или правила B изменены вручную')

# Accept static, unambiguous declarations only. Never infer a gateway by
# manufacturing a .1 address or reconfigure an interface with DHCP.
netplan = subprocess.run(['systemctl', 'is-active', '--quiet', 'systemd-networkd']).returncode == 0
if netplan:
    try:
        import yaml
    except ImportError:
        sys.exit('Для Netplan нужен системный пакет python3-yaml')
    sources = list(Path('/etc/netplan').glob('*.yaml'))
    require(len(sources) == 1 and not sources[0].is_symlink() and not list(Path('/run/netplan').glob('*.yaml')),
            'нужен один обычный файл Netplan в /etc/netplan')
    config = sources[0]
    require(not old or managed_config(config), 'файл Netplan не совпадает с сохранённым')
    original_text = config.read_text()
    doc = yaml.safe_load(original_text)
    network = doc['network']
    def card(dev, address):
        matches = [v for key, v in network.get('ethernets', {}).items() if v.get('set-name', key) == dev]
        require(len(matches) == 1, f'неоднозначная карта {dev} в Netplan')
        c = matches[0]
        if old:
            prior_routes, policy = old_cards.get(dev, ([], []))
            require(c.get('routing-policy', []) == policy, f'изменены правила {dev} в Netplan')
            c.pop('routing-policy', None)
            for route in prior_routes:
                require(route in c.get('routes', []), f'изменены маршруты {dev} в Netplan')
                c['routes'].remove(route)
            if dev == b:
                require(str(old) in c['addresses'] and str(B) not in c['addresses'], 'неоднозначные адреса B в Netplan')
                c['addresses'][c['addresses'].index(str(old))] = str(B)
        require(c.get('renderer', network.get('renderer', 'networkd')) == 'networkd' and not c.get('dhcp4') and
                str(address) in c.get('addresses', []) and not c.get('routing-policy'), f'нужен статический {address} на {dev} без routing-policy')
        return c
    ca, cb = card(a, A), card(b, B)
    gateways = [r.get('via') for r in ca.get('routes', []) if r.get('to') in ('default','0.0.0.0/0') and
                ':' not in str(r.get('via','')) and r.get('table',254) == 254]
    require(not any(r.get('table') in (1050,1058) for c in network.get('ethernets',{}).values()
                    for r in c.get('routes', [])), 'в Netplan уже указаны таблицы 1050 или 1058')
    if ca.get('gateway4'):
        gateways.append(ca['gateway4'])
    require(gateways == [primary[0].get('gateway')], f'шлюз {a} в Netplan не совпадает с активным')
    via = cb.pop('gateway4', None)
    for r in list(cb.get('routes', [])):
        if r.get('to') in ('default', '0.0.0.0/0') and ':' not in str(r.get('via', '')):
            require(not via and r.get('via') and not r.get('table') and set(r) <= {'to','via','metric','on-link'}, 'нестандартный default в Netplan')
            via = r['via']
            cb['routes'].remove(r)
else:
    require(shutil.which('ifquery') and shutil.which('ifup'), 'нужен Netplan/networkd или ifupdown')
    auto = set(subprocess.check_output(['ifquery','--list'],text=True).split())
    require({a,b} <= auto, 'обе карты должны запускаться автоматически через ifupdown')
    original_a = subprocess.check_output(['ifquery',a],text=True).splitlines()
    require(any(line in ('address: '+addr, 'address: '+str(A)) for line in original_a) and
            'gateway: '+str(primary[0].get('gateway')) in original_a,
            f'настройки {a} в ifupdown не совпадают с активными')
    files = [Path('/etc/network/interfaces'), *Path('/etc/network/interfaces.d').glob('*')]
    stanzas = []
    for f in files:
        if not f.is_file() or f.name.endswith(('~','.bak','.old')):
            continue
        text = f.read_text()
        for m in re.finditer(r'(?m)^[ \t]*iface[ \t]+' + re.escape(b) + r'[ \t]+inet[ \t]+(\S+)[^\n]*\n', text):
            end = re.search(r'(?m)^[ \t]*(?:iface|auto|allow-\S+|mapping|source|source-directory)\s', text[m.end():])
            stanzas.append((f, text, m, m.end()+end.start() if end else len(text)))
    require(len(stanzas) == 1, f'не найден единственный iface {b} inet static')
    config, text, m, end = stanzas[0]
    original_text = text
    if old:
        require(managed_config(config) and text[m.start():end].strip() == ifup_block(old, prior),
                'не совпадает управляемая секция ifupdown карты B')
        via = None
    else:
        require(m[1] == 'static' and not config.is_symlink(), 'ожидался статический ifupdown без ссылок')
        opts = {}
        for line in text[m.end():end].splitlines():
            fields = line.split()
            if not fields or fields[0].startswith('#'):
                continue
            require(len(fields)==2 and fields[0] in ('address','gateway','netmask','broadcast','metric') and fields[0] not in opts,
                    f'нестандартные настройки {b} в {config}, файл не изменён')
            opts[fields[0]] = fields[1]
        cidr = opts.get('address', '')
        if '/' not in cidr:
            cidr += '/' + opts.get('netmask', '32')
        require(ipaddress.IPv4Interface(cidr) == B and opts.get('broadcast', '+') in ('+',str(B.network.broadcast_address)),
                f'проверьте адрес и broadcast в {config}')
        via = opts.get('gateway')

active = secondary[0]['gateway'] if secondary else None
choices = {str(x) for x in (explicit, via, active) if x}
require(len(choices) <= 1, 'разные шлюзы B в параметрах, маршрутах или конфиге')
gateway = next(iter(choices), primary[0].get('gateway') if shared else None)
require(gateway, 'укажите шлюз второй карты через --client-gateway')
gw = ipaddress.IPv4Address(gateway)
require(gw not in (A.ip,B.ip) and not (gw.is_multicast or gw.is_unspecified or gw.is_loopback) and
        (gw in B.network or active or explicit), 'неподходящий шлюз IP B; для on-link укажите --client-gateway')

changes, cards = plan(B, gw)
if netplan:
    for dev, (routes, policy) in cards.items():
        c = cb if dev == b else ca
        c.setdefault('routes', []).extend(routes)
        c['routing-policy'] = policy

candidate = work/'stage'/config.relative_to('/')
candidate.parent.mkdir(parents=True)
if netplan:
    candidate.write_text(yaml.safe_dump(doc, sort_keys=False))
    subprocess.run(['netplan','generate','--root-dir',str(work/'stage')],check=True)
else:
    candidate.write_text(text[:m.start()].rstrip()+'\n\n'+ifup_block(B, changes)+'\n\n'+text[end:])
    subprocess.run(['ifup','--no-act','--force','-i',str(candidate),b],check=True,stdout=subprocess.DEVNULL)

operations = []
def operation(command, reverse=None):
    operations.append((shlex.join(command), shlex.join(reverse) if reverse else None))

def stage(path, src, perm):
    require(not path.is_symlink(), f'символическая ссылка: {path}')
    if path.exists():
        require(path.is_file(), f'ожидался обычный файл: {path}')
        if path.read_bytes() == src.read_bytes():
            return
        require(path == config, f'файл уже занят: {path}')
        original = work/'original'
        shutil.copy2(path, original)
        require(original.read_text() == original_text, f'файл {path} изменился во время настройки')
        perm = format(path.stat().st_mode & int(perm, 8), 'o')
        reverse = ['cp','-p',str(original),str(path)]
    else:
        reverse = ['rm','-f',str(path)]
    # Install beside the target first so a full filesystem cannot truncate
    # the provider configuration. Never use a predictable temporary path.
    temporary = path.with_name('.'+work.name+'-'+path.name+'.tmp')
    require(not temporary.exists() and not temporary.is_symlink(), f'временный файл занят: {temporary}')
    operation(['install','-m',perm,str(src),str(temporary)], ['rm','-f',str(temporary)])
    operation(['mv','-T',str(temporary),str(path)],reverse)

if config.name in ('50-cloud-init.yaml','50-cloud-init') and Path('/etc/cloud/cloud.cfg.d').is_dir():
    cloud = work/'cloud.cfg'
    cloud.write_text('network: {config: disabled}\n')
    stage(Path('/etc/cloud/cloud.cfg.d/99-zz-remna-dual.cfg'),cloud,'600')
config_step = len(operations)
stage(config,candidate,'600' if netplan else '644')
if netplan:
    operation(['netplan','generate'])
if shared:
    arp = work/'arp.conf'
    values = []
    for dev in (a,b):
        for key, value in [('arp_ignore',1),('arp_announce',2)]:
            name = f'net/ipv4/conf/{dev}/{key}'
            old = (Path('/proc/sys')/name).read_text().strip()
            require(int(old) <= value, f'нестандартный {name}')
            values.append(f'{name} = {value}\n')
            operation(['sysctl','-q','-w',f'{name}={value}'], ['sysctl','-q','-w',f'{name}={old}'])
    arp.write_text(''.join(values))
    stage(Path('/etc/sysctl.d/99-remna-dual-arp.conf'),arp,'644')
for kind, args in reversed(prior):
    if (kind, args) not in changes:
        operation(['ip','-4',kind,'del',*args],['ip','-4',kind,'add',*args])
for kind, args in changes:
    if (kind, args) not in prior:
        operation(['ip','-4',kind,'add',*args],['ip','-4',kind,'del',*args])
if secondary:
    spec = ['default','via',str(gw),'dev',b]
    if 'protocol' in secondary[0]:
        spec += ['proto',secondary[0]['protocol']]
    if 'metric' in secondary[0]:
        spec += ['metric',str(secondary[0]['metric'])]
    if 'prefsrc' in secondary[0]:
        spec += ['src', secondary[0]['prefsrc']]
    if 'onlink' in secondary[0].get('flags',[]):
        spec.append('onlink')
    restore = 'prepend' if defaults[0]['dev'] == b else 'append'
    operation(['ip','-4','route','del',*spec], ['ip','-4','route',restore,*spec])
if not netplan and subprocess.run(['systemctl','is-failed','--quiet','networking.service']).returncode == 0:
    up = {row.partition('=')[0] for row in Path('/run/network/ifstate').read_text().splitlines()}
    require(a in up and auto - up == {b}, 'networking.service: ошибка не ограничена второй картой')
    operation(['systemctl','start','networking.service'])

# Each inverse is enabled only after its corresponding operation succeeded.
with (work/'apply').open('w') as run, (work/'restore').open('w') as restore:
    for index, (command, reverse) in enumerate(operations):
        print(command,file=run)
        if reverse:
            print(f': > done.{index}',file=run)
    for index in reversed(range(len(operations))):
        reverse = operations[index][1]
        if not reverse:
            continue
        if netplan and index == config_step:
            reverse += ' && netplan generate'
        print(f'if [[ -f done.{index} ]]; then {reverse} && rm -f done.{index} || failed=1; fi',file=restore)
print(f'Шлюз IP B: {gw} ({b}). Основной маршрут через {a}. Файл: {config}')
PY
}

# Rollback is independent of the SSH session. Use one lock for the timer and
# the caller so an expired transaction can never be marked successful.
rollback_routing() {
    [[ -n $ROUTE_BACKUP ]] || return 0
    if [[ -e $ROUTE_BACKUP/pending ]]; then
        warn "Возвращаю маршруты из $ROUTE_BACKUP"
        if ! bash "$ROUTE_BACKUP/rollback.sh"; then
            warn "Проверьте $ROUTE_BACKUP/restore. Таймер отката оставлен активным."
            return 1
        fi
        systemctl stop "remna-${ROUTE_BACKUP##*/}.timer" >/dev/null 2>&1 || :
    elif [[ ! -f $ROUTE_BACKUP/rolled-back && ! -f $ROUTE_BACKUP/confirmed ]]; then
        # Planning failed before the first live change.
        rm -rf -- "$ROUTE_BACKUP"
    fi
    ROUTE_BACKUP=''
}

# End the SSH safety window after the host checks, not after package downloads.
# Keep pending for explicit rollback until the whole node change is committed.
finish_routing_checks() {
    [[ -n $ROUTE_BACKUP && ! -f $ROUTE_BACKUP/network-verified ]] || return 0
    (
        cd "$ROUTE_BACKUP"
        flock -x 8
        [[ -f pending ]] || die 'откат сети уже сработал; проверьте маршруты'
        : > network-verified
    ) 8>"$ROUTE_BACKUP/lock"
    systemctl stop "remna-${ROUTE_BACKUP##*/}.timer" || warn 'таймер уже завершился'
}

commit_routing() {
    [[ -n $ROUTE_BACKUP ]] || return 0
    finish_routing_checks
    mv "$ROUTE_BACKUP/pending" "$ROUTE_BACKUP/confirmed"
    ok "Маршруты проверены. Резервная копия: $ROUTE_BACKUP"
    ROUTE_BACKUP=''
}

apply_routing_plan() {
    cat > "$ROUTE_BACKUP/rollback.sh" <<'SH'
#!/bin/bash
set -eu
cd "${0%/*}"
exec 8>lock
flock -x 8
[[ -f pending ]] || exit 0
# A queued timer job can outlive systemctl stop. Explicit rollback still works.
if [[ ${1:-} == timer && -f network-verified ]]; then exit 0; fi
failed=0
# shellcheck disable=SC1091
source ./restore
((failed == 0)) && mv pending rolled-back
SH
    : > "$ROUTE_BACKUP/pending"
    systemd-run --quiet --unit="remna-${ROUTE_BACKUP##*/}" --on-active=3min --timer-property=AccuracySec=1s \
        /bin/bash "$ROUTE_BACKUP/rollback.sh" timer
    systemctl is-active --quiet "remna-${ROUTE_BACKUP##*/}.timer" || die 'не запущен таймер отката сети'
    (cd "$ROUTE_BACKUP"; flock -x 8; [[ -f pending ]]; timeout -k 5 90 bash -eu ./apply) 8>"$ROUTE_BACKUP/lock"
}

verify_host_egress() {
    local observed
    observed=$(curl -q --noproxy '*' -4fsS --max-time 10 https://checkip.amazonaws.com)
    [[ $observed == "$MGMT_IP" ]] || die "внешний IPv4 хоста не совпал с IP A $MGMT_IP"
}

configure_routing() {
    local local_ip
    if [[ $CLIENT_IFACE == "$IFACE" ]]; then
        [[ -z $ROUTING$CLIENT_GATEWAY ]] || die 'настройка маршрутов предназначена для двух разных сетевых карт'
        return 0
    fi
    PHASE=routing
    if routing_plan check; then
        if [[ $ONLY == replace-ip && ${address_added:-0} == 1 ]]; then
            die 'Адрес на отдельной карте с готовой маршрутизацией должен быть закреплён в ОС. Сохраните его у провайдера и повторите.'
        fi
        return 0
    fi
    read -r _ _ local_ip _ <<< "${SSH_CONNECTION:-}"
    [[ -z $local_ip || $local_ip == "$MGMT_IP" ]] || die 'подключитесь по SSH к IP A или используйте консоль хостера'
    warn "Сетевые настройки изменятся: IP A $MGMT_IP на $IFACE, IP B $CLIENT_IP на $CLIENT_IFACE. Нужна консоль хостера. Для 50-cloud-init отключается перезапись сети."
    choose ROUTING 'Настроить маршрутизацию двух карт?' нет
    [[ $ROUTING == 1 ]] || die 'настройте маршруты вручную или повторите с --configure-routing'
    ROUTE_BACKUP=$(mktemp -d "$STATE_DIR/routing-XXXXXXXX")
    routing_plan prepare "${1:-}"
    apply_routing_plan
    routing_plan check
    verify_host_egress
}

# Re-evaluate the provider's route on every boot, never replay an old gateway.
# A rollback only reverses our exact change, not a concurrent DHCP update.
render_source_route() {
    cat <<'PY'
import ipaddress, json, subprocess, sys
from pathlib import Path

def ip(*args):
    return subprocess.check_output(['ip', '-4', *args], text=True)

def default_route():
    lines = ip('-o', 'route', 'show', 'table', 'main', 'default').splitlines()
    if len(lines) != 1:
        sys.exit('Для выбора IP A нужен единственный маршрут default IPv4 в main.')
    return lines[0].split()

def with_source(route, dev, address):
    # Preserve the exact gateway, onlink, protocol, metric and link settings.
    fields = {}
    i = 1
    while i < len(route):
        key = route[i]
        if key == 'onlink':
            i += 1
            continue
        if key not in ('via','dev','proto','scope','metric','src','mtu','advmss') or key in fields or i+1 >= len(route):
            sys.exit('Нестандартный маршрут default. Автоматическая смена src отменена.')
        fields[key] = route[i+1]
        i += 2
    if route[0] != 'default' or fields.get('dev') != dev or fields.get('via') == address:
        sys.exit('Проверьте карту и шлюз основного маршрута IPv4.')
    result = route.copy()
    if 'src' in fields:
        result[result.index('src')+1] = address
    else:
        result += ['src', address]
    return result

def apply(dev, address, save):
    target = str(ipaddress.IPv4Address(address))
    links = json.loads(ip('-j','addr','show'))
    owners = [link['ifname'] for link in links for a in link['addr_info'] if a['local'] == target]
    if owners != [dev]:
        sys.exit(f'Нужна единственная привязка IP A на {dev}.')
    old = default_route()
    wanted = with_source(old, dev, target)
    if old != wanted:
        if save:
            Path('original').write_text(json.dumps([old, dev, target]))
        ip('route','change',*wanted)
    for dst in ('1.1.1.1','8.8.8.8'):
        if dst == target:
            continue
        active = json.loads(ip('-j','route','get',dst))[0]
        if active.get('dev') != dev or active.get('prefsrc') != target:
            sys.exit(f'Выход к {dst} не через IP A на {dev}. Проверьте ip rule.')

if sys.argv[1] == 'rollback':
    if Path('original').exists():
        previous, dev, target = json.loads(Path('original').read_text())
        current = default_route()
        if current != previous:
            def without_source(route):
                if 'src' not in route:
                    return route
                i = route.index('src')
                return route[:i] + route[i+2:]
            if without_source(previous) != without_source(current) or current != with_source(current,dev,target):
                sys.exit('Маршрут изменён извне. Не перезаписываю его при откате.')
            ip('route','change',*previous)
elif sys.argv[1] == 'boot':
    settings = dict(line.split('=',1) for line in Path(__file__).with_name('settings.conf').read_text().splitlines())
    apply(settings['IFACE'], settings['MGMT_IP'], False)
else:
    apply(sys.argv[2], sys.argv[3], True)
PY
}

configure_source_route() {
    local unit=remna-source.service file=$STATE_DIR/source-route service=/etc/systemd/system/remna-source.service
    ROUTE_BACKUP=$(mktemp -d "$STATE_DIR/routing-XXXXXXXX")
    render_source_route > "$ROUTE_BACKUP/source-route"
    cat > "$ROUTE_BACKUP/$unit" <<EOF
# Managed by remna-install
[Unit]
Description=Preferred source IPv4 for the node
Wants=network-online.target
After=network-online.target remna-address.service
Before=docker.service nginx.service
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I $file boot
[Install]
WantedBy=multi-user.target
EOF
    printf 'python3 -I ./source-route apply %q %q\n' "$IFACE" "$MGMT_IP" > "$ROUTE_BACKUP/apply"
    echo 'python3 -I ./source-route rollback || failed=1' > "$ROUTE_BACKUP/restore"
    if [[ -e $file || -L $file || -e $service || -L $service ]]; then
        if [[ -L $file || -L $service ]] || ! cmp -s "$file" "$ROUTE_BACKUP/source-route" ||
           ! cmp -s "$service" "$ROUTE_BACKUP/$unit" || ! systemctl is-enabled --quiet "$unit"; then
            die "Проверьте $file и $service: файлы изменены или служба отключена."
        fi
    else
        if systemctl cat "$unit" >/dev/null 2>&1; then die "Уже есть чужая служба $unit"; fi
        cat >> "$ROUTE_BACKUP/apply" <<EOF
: > installing
install -m 600 source-route $file
install -m 644 $unit $service
systemctl daemon-reload
systemctl enable $unit
EOF
        cat >> "$ROUTE_BACKUP/restore" <<EOF
if [[ -f installing ]]; then
    if [[ -e $service ]]; then systemctl disable $unit || failed=1; fi
    rm -f -- $service $file || failed=1
    systemctl daemon-reload || failed=1
fi
EOF
    fi
    apply_routing_plan
    verify_host_egress
    ok "Исходящий IPv4 хоста: $MGMT_IP ($IFACE). Шлюз не менялся."
}

# Return the exact interface/CIDR holding an address. No regexp matching of IPs.
address_info() {
    ip -o -4 addr show | awk -v target="$1" '{split($4, a, "/"); if (a[1] == target) {sub(/@.*/, "", $2); print $2, a[2]}}'
}

collect_settings() {
    local suggested='' route='' field='' existing_iface='' existing_prefix='' info
    local -a fields
    if [[ -z $WS ]]; then
        if ((NON_INTERACTIVE)); then WS=1; else
            choose WS 'Настроить nginx, WebSocket и TCP/TLS? Нет — свои порты Xray' да
        fi
    fi
    set_layout "$WS"
    if ((NON_INTERACTIVE == 0)); then
        if ((WS)); then
            printf '    %s\n' 'Домены WS и TCP должны указывать на клиентский IPv4, без AAAA.' \
                "Оба домена попадут в публичные журналы сертификатов Let's Encrypt."
        else
            log 'Без nginx. Для Caddy: local:27020/tcp или host. В host порты открывает профиль на самой VPS!'
            log 'В host укажите listen=127.0.0.1 за прокси или клиентский IPv4 для публичного входа. Без listen — все адреса.'
        fi
    fi
    if [[ -z $NETWORK_MODE ]] && ((NON_INTERACTIVE == 0)); then
        prompt NETWORK_MODE 'Схема сети: 1 — один IPv4, 2 — два IPv4 (IP A и IP B)' "${prior[NETWORK_MODE]:-2}"
    fi
    if [[ -n $NETWORK_MODE && $NETWORK_MODE != single && $NETWORK_MODE != dual ]]; then
        die 'режим сети: single или dual'
    fi
    if [[ -z $NAME ]]; then
        while :; do
            prompt NAME 'Имя ноды в панели (например node01)' "${prior[NAME]:-}"
            valid_node_name "$NAME" && break
            warn "$NAME_RULE"
        done
    fi
    if [[ $MODE == install && -z $MGMT_IP ]]; then
        # A second NIC may already have won the default route. Prefer the local
        # endpoint of this SSH connection when proposing the management IP.
        read -r _ _ suggested _ <<< "${SSH_CONNECTION:-}"
        if ! valid_node_ip "$suggested" || [[ -z $(address_info "$suggested") ]]; then
            suggested=''
            route=$(ip -4 route get 1.1.1.1)
            read -r -a fields <<< "$route"
            for field in "${!fields[@]}"; do
                if [[ ${fields[$field]} == src ]]; then suggested=${fields[$((field+1))]}; break; fi
            done
        fi
    fi
    if ((EDIT_INSTALL)); then
        if [[ -n $(address_info "${prior[MGMT_IP]}") ]]; then
            suggested=${prior[MGMT_IP]}
        else
            warn "Прежний IP A ${prior[MGMT_IP]} отсутствует. Укажите новый адрес, назначенный в ОС."
            if [[ ${prior[NETWORK_MODE]} == dual && $suggested == "${prior[CLIENT_IP]}" ]]; then suggested=''; fi
        fi
    fi
    [[ -n $MGMT_IP ]] || prompt MGMT_IP 'IP A (панель / выход)' "$suggested"
    if [[ -z $NETWORK_MODE ]]; then
        if [[ -n $CLIENT_IP && $CLIENT_IP != "$MGMT_IP" ]]; then NETWORK_MODE=dual; else NETWORK_MODE=single; fi
    fi
    if [[ $MODE == install ]]; then
        if ! valid_node_ip "$MGMT_IP"; then die 'некорректный IPv4 сервера'; fi
        info=$(address_info "$MGMT_IP")
        read -r existing_iface existing_prefix <<< "$info"
        [[ -n $existing_iface ]] || die "IP A $MGMT_IP отсутствует на сервере"
        IFACE=${IFACE:-$existing_iface}
        [[ $IFACE == "$existing_iface" ]] || die 'интерфейс не совпадает с интерфейсом IP A'
        if [[ $NETWORK_MODE == single ]]; then
            if [[ -n $CLIENT_IP && $CLIENT_IP != "$MGMT_IP" ]]; then die 'для single уберите IP B: используется один IPv4'; fi
            CLIENT_IP=$MGMT_IP
            [[ -z $CLIENT_PREFIX || $CLIENT_PREFIX == "$existing_prefix" ]] || die "IP A уже настроен как /$existing_prefix"
            CLIENT_PREFIX=$existing_prefix
        else
            if ((EDIT_INSTALL)) && [[ ${prior[NETWORK_MODE]} == dual ]]; then
                prompt CLIENT_IP 'IP B (клиентский вход)' "${prior[CLIENT_IP]}"
            fi
            [[ -n $CLIENT_IP ]] || prompt CLIENT_IP 'IP B (клиентский вход)'
            if ! valid_node_ip "$CLIENT_IP"; then die 'некорректный IPv4 сервера'; fi
            [[ $CLIENT_IP != "$MGMT_IP" ]] || die 'IP A и IP B должны отличаться'
            info=$(address_info "$CLIENT_IP")
            [[ $info != *$'\n'* ]] || die 'IP B найден на нескольких интерфейсах.'
            read -r existing_iface existing_prefix <<< "$info"
            if [[ -n $existing_iface ]]; then
                CLIENT_IFACE=${CLIENT_IFACE:-$existing_iface}
                [[ $existing_iface == "$CLIENT_IFACE" ]] || die "IP B перемещён с $CLIENT_IFACE на $existing_iface"
                CLIENT_PREFIX=${CLIENT_PREFIX:-$existing_prefix}
                [[ $CLIENT_PREFIX == "$existing_prefix" ]] || die "IP B уже настроен как /$existing_prefix"
            elif ((EDIT_INSTALL)) && [[ ${prior[NETWORK_MODE]} == dual ]]; then
                CLIENT_IFACE=${prior[CLIENT_IFACE]}
                if [[ ${prior[CLIENT_IP]} == "$CLIENT_IP" ]]; then
                    prompt CLIENT_PREFIX 'Префикс IP B по данным провайдера' "${prior[CLIENT_PREFIX]}"
                fi
            elif [[ -n $CLIENT_IFACE && $CLIENT_IFACE != "$IFACE" ]]; then
                die "Восстановите IP B на $CLIENT_IFACE в сетевых настройках ОС"
            fi
            [[ -n $CLIENT_PREFIX ]] || prompt CLIENT_PREFIX 'Префикс IP B по данным провайдера (например 24 или 32)'
        fi
    else
        IFACE=${IFACE:-eth0}
        if [[ $NETWORK_MODE == single ]]; then
            if [[ -n $CLIENT_IP && $CLIENT_IP != "$MGMT_IP" ]]; then die 'для single уберите IP B: используется один IPv4'; fi
            CLIENT_IP=$MGMT_IP
            CLIENT_PREFIX=${CLIENT_PREFIX:-32}
        else
            [[ -n $CLIENT_IP ]] || prompt CLIENT_IP 'IP B (клиентский вход)'
            if ! valid_node_ip "$CLIENT_IP"; then die 'некорректный IPv4 сервера'; fi
            [[ $CLIENT_IP != "$MGMT_IP" ]] || die 'IP A и IP B должны отличаться'
            [[ -n $CLIENT_PREFIX ]] || prompt CLIENT_PREFIX 'Префикс IP B по данным провайдера (например 24 или 32)'
        fi
    fi
    if ((WS)); then
        if [[ -z $NODE_PORT || -z $HTTP_PORT || -z $WS_PORT || -z $TCP_PORT || -z $WS_DOMAIN || -z $TCP_DOMAIN || -z $EMAIL ]]; then
            section 'Порты и домены'
        fi
    elif [[ -z $NODE_PORT || -z $INBOUND_PORTS ]]; then
        section 'Порты'
    fi
    collect_ports
    if (( ! WS )); then
        if [[ -z $INBOUND_PORTS ]]; then
            while :; do
                prompt INBOUND_PORTS 'Порты Xray (host, список 443/tcp,local:27020/tcp или none — только API)' "${prior[INBOUND_PORTS]:-none}"
                parse_inbounds && break
                warn "$INBOUND_RULE"
            done
        fi
        return 0
    fi
    [[ -n $WS_DOMAIN ]] || prompt WS_DOMAIN 'Домен WebSocket (без https://)' "${prior[WS_DOMAIN]:-}"
    [[ -n $TCP_DOMAIN ]] || prompt TCP_DOMAIN 'Домен TCP/TLS (без https://)' "${prior[TCP_DOMAIN]:-}"
    if ((EDIT_INSTALL)); then prompt WS_PATH 'Внешний путь WebSocket' "${prior[WS_PATH]}"; fi
    if [[ -z $WS_PATH ]]; then
        WS_PATH="/$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    fi
    [[ -n $EMAIL ]] || prompt EMAIL "Email для сертификата Let's Encrypt" "${prior[EMAIL]:-}"
}

validate_settings() {
    valid_node_name "$NAME" || die "$NAME_RULE"
    if ! valid_node_ip "$MGMT_IP" || ! valid_node_ip "$CLIENT_IP"; then die 'некорректный IPv4 сервера'; fi
    CLIENT_IFACE=${CLIENT_IFACE:-$IFACE}
    case $NETWORK_MODE in
        single)
            [[ $CLIENT_IP == "$MGMT_IP" && $CLIENT_IFACE == "$IFACE" ]] || die 'в режиме single IP A и IP B должны совпадать'
            ;;
        dual)
            [[ $MGMT_IP != "$CLIENT_IP" ]] || die 'IP A и IP B должны отличаться'
            ;;
        *) die 'режим сети: single или dual' ;;
    esac
    [[ $CLIENT_PREFIX =~ ^([1-9]|[12][0-9]|3[0-2])$ ]] || die 'префикс IP B: 1–32'
    local iface_pattern='^[a-zA-Z0-9_][a-zA-Z0-9_.:-]{0,14}$'
    [[ $IFACE =~ $iface_pattern && $CLIENT_IFACE =~ $iface_pattern ]] || die 'некорректное имя интерфейса'
    if (( ! WS )); then
        parse_inbounds || die "$INBOUND_RULE"
        validate_ports NODE_PORT
        return 0
    fi
    if ! valid_domain "$WS_DOMAIN" || ! valid_domain "$TCP_DOMAIN"; then die 'некорректный домен (только ASCII / punycode, без схемы URL)'; fi
    [[ $WS_DOMAIN != "$TCP_DOMAIN" ]] || die 'для WS и TCP/TLS нужны разные домены'
    [[ $WS_PATH =~ ^/[a-zA-Z0-9/_-]{1,160}$ && $WS_PATH != *//* ]] || die 'путь WS: / и латинские буквы, цифры, дефис, подчёркивание, без //'
    validate_ports "${PORT_KEYS[@]}"
    valid_email "$EMAIL" || die 'некорректный email'
}

settings() {
    local key
    for key in "${SETTING_KEYS[@]}"; do
        printf '%s=%s\n' "$key" "${!key}"
    done
}

render_main_nginx() {
    local workers='events { worker_connections 768; }'
    if ((TUNED)); then
        workers='worker_rlimit_nofile 65536;
events { worker_connections 8192; }'
    fi
    cat <<NGINX
user www-data;
worker_processes auto;
pid /run/nginx.pid;
error_log /var/log/nginx/error.log;
include /etc/nginx/modules-enabled/*.conf;
$workers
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
    local upstream=$WS_UPSTREAM
    if [[ ${1:-} == before-shared ]]; then upstream=''; fi
    if ((${#WS_DOMAIN} > 46 || ${#TCP_DOMAIN} > 46)); then echo 'server_names_hash_bucket_size 512;'; fi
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
        proxy_pass http://127.0.0.1:$WS_PORT$upstream;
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
    if ((${#TCP_DOMAIN} > 46)); then echo 'map_hash_bucket_size 512;'; fi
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

# A single number can serve both protocols. Reserve it only once in the netns.
container_ports() {
    local binding ports=$NODE_PORT
    if ((WS)); then
        ports+=",$WS_PORT,$TCP_PORT"
    else
        for binding in "${INBOUNDS[@]}" "${LOCAL_INBOUNDS[@]}"; do
            [[ ,$ports, == *,"${binding%/*}",* ]] || ports+=",${binding%/*}"
        done
    fi
    printf '%s\n' "$ports"
}

# RemnaNode calls HTTPS listen(NODE_PORT) with no host. In host networking
# Docker cannot pin this socket to A. Restrict only this HTTPS listener, not
# RemnaNode's internal Unix sockets or the listeners managed by Xray.
render_api_bind() {
    cat <<'JS'
'use strict';
const { Server } = require('node:https');
const { REMNA_API_IP: address, NODE_PORT: port } = process.env;
if (!require('node:net').isIPv4(address)) throw new Error('Missing API IPv4');
const listen = Server.prototype.listen;
Server.prototype.listen = function (options, ...args) {
    if (Number(options?.port ?? options) !== Number(port)) return listen.call(this, options, ...args);
    const callback = typeof args.at(-1) === 'function' ? args.pop() : undefined;
    const bound = typeof options === 'object' ? {...options, host: address} : {port: Number(port), host: address};
    return listen.call(this, bound, callback);
};
JS
}

render_compose() {
    local limits='' mount='' confdir='' binding
    # The previous layout is used only to identify an unmodified managed file.
    if [[ ${1:-} != before-shared ]]; then
        confdir="      XRAY_LOCATION_CONFDIR: $LOCAL_CONFIG
"
        mount="    volumes:
      - ./logs:/var/log/remnanode
      - ./xray-local:$LOCAL_CONFIG:ro
"
    fi
    if ((TUNED)); then
        limits="    ulimits:
      nofile: {soft: 262144, hard: 262144}
"
        if [[ $INBOUND_PORTS != host ]]; then
            limits+="    sysctls:
      net.ipv4.ip_local_reserved_ports: \"$(container_ports)\"
      net.ipv4.udp_rmem_min: \"16384\"
      net.ipv4.udp_wmem_min: \"16384\"
"
        fi
    fi
    cat <<EOF
services:
  remnanode:
    image: $NODE_IMAGE
    container_name: remnanode
    restart: unless-stopped
    environment:
${confdir}      NODE_PORT: "$NODE_PORT"
      SECRET_KEY: "\${SECRET_KEY:?Use the SECRET_KEY supplied by your Remnawave panel}"
EOF
    if [[ $INBOUND_PORTS == host ]]; then
        cat <<EOF
      REMNA_API_IP: "$MGMT_IP"
      REMNA_CLIENT_IP: "$CLIENT_IP"
      NODE_OPTIONS: "--max-http-header-size=65536 --require=$LOCAL_CONFIG/bind-api.cjs"
${mount}    network_mode: host
EOF
    else
        printf '    ports:\n      - "%s:%s:%s/tcp"\n' "$MGMT_IP" "$NODE_PORT" "$NODE_PORT"
        if ((WS)); then
            printf '      - "127.0.0.1:%s:%s/tcp"\n' "$WS_PORT" "$WS_PORT" "$TCP_PORT" "$TCP_PORT"
        else
            for binding in "${INBOUNDS[@]}"; do
                printf '      - "%s:%s:%s"\n' "$CLIENT_IP" "${binding%/*}" "$binding"
            done
            for binding in "${LOCAL_INBOUNDS[@]}"; do
                printf '      - "127.0.0.1:%s:%s"\n' "${binding%/*}" "$binding"
            done
        fi
        printf '%s    networks: [egress]\n' "$mount"
    fi
    cat <<EOF
${limits}    logging:
      driver: local
      options:
        max-size: "10m"
        max-file: "3"
EOF
    [[ $INBOUND_PORTS != host ]] || return 0
    cat <<EOF
networks:
  egress:
    driver: bridge
    name: ${NAME}_exit
    driver_opts:
      com.docker.network.host_ipv4: "$MGMT_IP"
EOF
    if (( ! WS )); then printf '      com.docker.network.bridge.name: remna-node0\n'; fi
}

# A forwarded Docker reply is routed before reverse DNAT restores its source
# to B. Match only replies to connections originally addressed to B, never
# container-initiated traffic. The stable bridge name also survives recreation.
render_reply_policy() {
    cat <<'SH'
#!/bin/bash
set -euo pipefail
mode=$1 client=$2 dev=$3
mark=0x524d4e41
pref=1059
match=(-i remna-node0 -m conntrack --ctstate DNAT --ctdir REPLY --ctorigdst "$client" -m mark --mark 0 -j MARK --set-mark "$mark")
rule=$(ip -N -4 rule show pref "$pref")
if [[ $mode == stop ]]; then
    if iptables -w 5 -t mangle -C PREROUTING "${match[@]}" 2>/dev/null; then
        iptables -w 5 -t mangle -D PREROUTING "${match[@]}"
    fi
    if [[ $rule == *"fwmark $mark "* ]]; then ip -4 rule del pref "$pref" fwmark "$mark"; fi
    exit 0
fi
# Reuse the provider's policy table if the VPS was already correctly routed.
table=$(ip -N -j -4 route get 1.1.1.1 from "$client" | python3 -I -c '
import json, sys
route = json.load(sys.stdin)[0]
if route.get("dev") != sys.argv[1] or not str(route.get("table", "")).isdigit():
    sys.exit("Для ответов Docker нужна отдельная таблица маршрутов IP B")
print(int(route["table"]))' "$dev")
if [[ -n $rule && ! $rule =~ ^1059:[[:space:]]+from[[:space:]]+all[[:space:]]+fwmark[[:space:]]+$mark[[:space:]]+lookup[[:space:]]+$table[[:space:]]*$ ]]; then
    echo 'Приоритет 1059 занят другим правилом.' >&2
    exit 1
fi
if [[ $mode == check ]]; then
    [[ -n $rule ]] && iptables -w 5 -t mangle -C PREROUTING "${match[@]}" || exit 1
else
    if [[ -z $rule ]]; then ip -4 rule add pref "$pref" fwmark "$mark" lookup "$table"; fi
    if ! iptables -w 5 -t mangle -C PREROUTING "${match[@]}" 2>/dev/null; then
        if ! iptables -w 5 -t mangle -A PREROUTING "${match[@]}"; then
            if [[ -z $rule ]]; then ip -4 rule del pref "$pref" fwmark "$mark" lookup "$table"; fi
            exit 1
        fi
    fi
fi
SH
}

# Match the external port before the proxy or Docker loopback hop.
select_shaper_ports() {
    # A legacy policy has no override. Never import live state into --render.
    if [[ -z $SHAPER_PORTS && $MODE != render && -f $SHAPER_DIR/ports ]]; then
        SHAPER_PORTS=$(<"$SHAPER_DIR/ports")
    fi
    resolve_shaper_ports || die "$SHAPER_PORT_RULE"
}

shaper_scope() {
    local IFS=,
    printf '%s %s %s' "$CLIENT_IFACE" "$CLIENT_IP" "${SHAPED[*]}"
}

render_shaper() {
    local dir=$1 ip binding proto quota=${QUOTA:-0/0} penalty=${PENALTY:-0/0}
    local -a octets
    select_shaper_ports
    mkdir -m 700 "$dir"
    printf '%s\n' "${SHAPER_PORTS:-auto}" > "$dir/ports"
    printf '%s %s %s %s\n' "$(shaper_scope)" "$LIMIT" "$quota" "$penalty" > "$dir/policy"
    IFS=. read -r -a octets <<< "$CLIENT_IP"
    printf -v ip '%02x' "${octets[@]}"
    {
        printf '#define LOCAL_IP 0x%sU\n' "$ip"
        printf '#define DOWNLOAD %sULL\n#define UPLOAD %sULL\n' "${LIMIT%/*}" "${LIMIT#*/}"
        printf '#define QUOTA_BYTES %sULL\n#define WINDOW_NS %sULL\n' \
            "$(( ${quota%/*} * 1048576 ))" "$(( ${quota#*/} * 1000000000 ))"
        printf '#define PENALTY %sULL\n#define PENALTY_NS %sULL\n' \
            "${penalty%/*}" "$(( ${penalty#*/} * 1000000000 ))"
        printf 'static inline int published(unsigned binding) {\n    switch (binding) {\n'
        for binding in "${SHAPED[@]}"; do
            proto=6
            if [[ $binding == */udp ]]; then proto=17; fi
            printf '    case (%dU << 16) | %dU:\n' "$proto" "${binding%/*}"
        done
        printf '        return 1;\n    default: return 0;\n    }\n}\n'
        cat <<'BPF'
#include <linux/bpf.h>
#include <linux/if_ether.h>
#include <linux/ip.h>
#include <linux/pkt_cls.h>
#include <bpf/bpf_endian.h>
#include <bpf/bpf_helpers.h>

struct prefix { __u32 bits; __be32 address; };
struct {
    __uint(type, BPF_MAP_TYPE_LPM_TRIE);
    __uint(map_flags, BPF_F_NO_PREALLOC);
    __uint(max_entries, 65536);
    __type(key, struct prefix);
    __type(value, __u8);
} exemptions SEC(".maps");

struct client {
    __u64 next, start, bytes, until;
};
struct {
    __uint(type, BPF_MAP_TYPE_LRU_HASH);
    __uint(max_entries, 65536);
    __type(key, __be32);
    __type(value, struct client);
} clients SEC(".maps");

// Kernels such as 5.15 cannot store spin locks in an LRU hash. Stripe
// locks, not rate buckets: two addresses never share quota or queue time.
struct guard { struct bpf_spin_lock lock; };
struct {
    __uint(type, BPF_MAP_TYPE_ARRAY);
    __uint(max_entries, 4096);
    __type(key, __u32);
    __type(value, struct guard);
} guards SEC(".maps");

static __always_inline int limit(struct __sk_buff *skb, int upload, int pace)
{
    struct iphdr ip;
    __be16 ports[2];
    if (bpf_skb_load_bytes(skb, ETH_HLEN, &ip, sizeof(ip)) || ip.version != 4 ||
        ip.ihl < 5 || (ip.frag_off & bpf_htons(0x1fff)) ||
        (upload ? ip.daddr : ip.saddr) != bpf_htonl(LOCAL_IP) ||
        bpf_skb_load_bytes(skb, ETH_HLEN + 4 * ip.ihl, ports, sizeof(ports)) ||
        !published(((__u32)ip.protocol << 16) | bpf_ntohs(ports[upload])))
        return TC_ACT_UNSPEC;

    __be32 peer = upload ? ip.saddr : ip.daddr;
    struct prefix key = {32, peer};
    if (bpf_map_lookup_elem(&exemptions, &key)) return TC_ACT_UNSPEC;
    struct client *c = bpf_map_lookup_elem(&clients, &peer);
    if (!c) {
        struct client empty = {};
        bpf_map_update_elem(&clients, &peer, &empty, BPF_NOEXIST);
        c = bpf_map_lookup_elem(&clients, &peer);
        if (!c) return TC_ACT_UNSPEC;
    }
    __u32 stripe = (peer * 2654435761U) >> 20;
    struct guard *g = bpf_map_lookup_elem(&guards, &stripe);
    if (!g) return TC_ACT_UNSPEC;
    __u64 now = bpf_ktime_get_ns(), len = skb->len, earliest = pace ? skb->tstamp : 0;
    __u64 rate = upload ? UPLOAD : DOWNLOAD;
    bpf_spin_lock(&g->lock);
    if (QUOTA_BYTES) {
        if (c->until && now >= c->until) {
            c->until = 0;
            c->start = 0;
        }
        if (!c->until && (!c->start || now >= c->start + WINDOW_NS)) {
            c->start = now;
            c->bytes = 0;
        }
        if (c->until) rate = PENALTY;
    }
    // Charge accepted bytes, including GSO/GRO batches. A full queue drops
    // excess traffic; dropped bytes cannot extend a penalty indefinitely.
    __u64 departure = c->next > now ? c->next : now;
    if (earliest > departure) departure = earliest;
    if (departure > now + (pace ? 250000000ULL : 50000000ULL)) {
        bpf_spin_unlock(&g->lock);
        return TC_ACT_SHOT;
    }
    if (QUOTA_BYTES && !c->until) {
        c->bytes += len;
        if (c->bytes > QUOTA_BYTES) {
            c->until = now + PENALTY_NS;
            rate = PENALTY;
        }
    }
    c->next = departure + (len * 8000ULL + rate - 1) / rate;
    bpf_spin_unlock(&g->lock);
    if (pace) skb->tstamp = departure;
    return TC_ACT_UNSPEC;
}

SEC("tc/up") int remna_up(struct __sk_buff *s) { return limit(s, 1, 0); }
SEC("tc/down") int remna_down(struct __sk_buff *s) { return limit(s, 0, 1); }
SEC("tc/police") int remna_police(struct __sk_buff *s) { return limit(s, 0, 0); }
char remna_license[] SEC("license") = "GPL";
BPF
    } > "$dir/limit.c"
    render_shaper_control > "$dir/control"
}

render_shaper_control() {
    cat <<'PY'
# Managed by remna-install
import ctypes as ct, errno, hashlib, ipaddress, json, os, pathlib, re, struct, subprocess, sys

base = pathlib.Path(__file__).parent
mode = sys.argv[1]

def network(value):
    try:
        if re.fullmatch(r'[0-9.]+(?:/[1-9][0-9]?)?', value):
            return ipaddress.IPv4Network(value, strict=True)
    except ValueError:
        pass
    sys.exit('Нужен IPv4 или адрес сети с префиксом 1–32 без установленных битов хоста.')

def read_entries(path):
    if path.is_symlink() or (path.exists() and not path.is_file()):
        sys.exit('Для белого списка нужен обычный файл.')
    return {network(s) for s in path.read_text().splitlines()} if path.exists() else set()

# Also runs standalone before the first limit, or with an older installed control.
if mode == 'edit':
    path, action, value = sys.argv[2:]
    entries = read_entries(pathlib.Path(path))
    if action == 'add':
        entries.add(network(value))
    elif action == 'remove':
        entries.discard(network(value))
    elif action == 'clear':
        entries.clear()
    elif action != 'list':
        sys.exit('Неизвестное действие белого списка')
    if len(entries) > 65536:
        sys.exit('Лимит белого списка: 65536 записей.')
    for net in sorted(entries):
        print(net.network_address if net.prefixlen == 32 else net)
    sys.exit(0)

whitelist = base.parent / 'shaper-whitelist'
dev, address, ports, rates, quota, penalty = (base / 'policy').read_text().split()
obj = base / ('remna-' + hashlib.sha256((base / 'limit.c').read_bytes()).hexdigest()[:16] + '.o')
pref, handle = '47831', '0x524d'

def tc(*args, show=False):
    cmd = ['tc', '-j', *args] if show else ['tc', *args]
    result = subprocess.run(cmd, check=True, stdout=subprocess.PIPE if show else None)
    if show:
        return json.loads(result.stdout)

if mode == 'build':
    subprocess.run(['clang', '-O2', '-g', '-target', 'bpf', '-fno-jump-tables',
                    '-I/usr/include/x86_64-linux-gnu', '-c', str(base / 'limit.c'), '-o', str(obj)], check=True)
    sys.exit(0)

if mode not in ('apply', 'stop', 'check', 'preflight', 'sync'):
    sys.exit('Неизвестная операция шейпера')
if mode == 'stop' and not (pathlib.Path('/sys/class/net') / dev).exists():
    sys.exit(0)
queues = tc('qdisc', 'show', 'dev', dev, show=True)
root = next((q['kind'] for q in queues if q.get('root')), '')
leaves = [q for q in queues if q['kind'] not in ('clsact', 'ingress', 'mq')]
fq = root in ('fq', 'mq') and leaves and all(q['kind'] == 'fq' and
    q.get('options', {}).get('pacing', True) for q in leaves)
sections = {'ingress': 'tc/up', 'egress': 'tc/down' if fq else 'tc/police'}

programs = {}

def attached(hook):
    entries = [entry for entry in tc('filter', 'show', 'dev', dev, hook, show=True)
               if entry.get('pref') == int(pref) and entry.get('chain', 0) == 0]
    if not entries:
        return False
    rules = [entry for entry in entries if 'options' in entry]
    if len(rules) == 1 and rules[0]['kind'] == 'bpf' and rules[0]['protocol'] == 'ip':
        opt = rules[0]['options']
        if int(str(opt.get('handle', 0)), 0) == int(handle, 0):
            for section in ('tc/up','tc/down','tc/police'):
                if opt.get('bpf_name') == f'{obj.name}:[{section}]':
                    programs[hook] = opt.get('prog', opt).get('id')
                    return section
    sys.exit(f'{dev} {hook}: приоритет {pref} занят чужим фильтром. Не изменяю его.')

def detach(hook):
    if attached(hook):
        tc('filter', 'del', 'dev', dev, hook, 'protocol', 'ip', 'pref', pref, 'handle', handle, 'bpf')

# tc loads a separate map per hook. Only follow the IDs of our verified filters;
# never find maps by global name or leave pins behind after the service stops.
def exemption_map(prog_id):
    ids = (ct.c_uint32 * 16)()
    info = ct.create_string_buffer(64)
    # Linux bpf_prog_info through nr_map_ids and the aligned map_ids pointer.
    struct.pack_into('=IQ', info, 52, len(ids), ct.addressof(ids))
    fd = bpf.bpf_prog_get_fd_by_id(prog_id)
    try:
        bpf.bpf_obj_get_info_by_fd(fd, info, ct.byref(ct.c_uint32(len(info))))
    finally:
        os.close(fd)
    for map_id in ids[:struct.unpack_from('=I', info, 52)[0]]:
        fd = bpf.bpf_map_get_fd_by_id(map_id)
        meta = ct.create_string_buffer(40)  # bpf_map_info through name
        bpf.bpf_obj_get_info_by_fd(fd, meta, ct.byref(ct.c_uint32(len(meta))))
        if meta.raw[24:40].rstrip(b'\0') == b'exemptions' and struct.unpack_from('=II', meta, 8) == (8, 1):
            return fd
        os.close(fd)
    sys.exit('Не найдена карта исключений шейпера.')

def checked(result, function, args):
    if result < 0:
        err = ct.get_errno()
        raise OSError(err, f'{function.__name__}: {os.strerror(err)}')
    return result

def map_keys(fd):
    keys, last, key = set(), None, ct.create_string_buffer(8)
    while bpf.bpf_map_get_next_key(fd, last, key) == 0:
        last = key.raw
        keys.add(last)
    if ct.get_errno() != errno.ENOENT:
        raise OSError(ct.get_errno(), 'Не удалось прочитать исключения')
    return keys

def replace_keys(fd, old, new):
    for key in old - new:
        bpf.bpf_map_delete_elem(fd, key)
    for key in new - old:
        bpf.bpf_map_update_elem(fd, key, b'\1', ct.c_uint64(0))

def sync_exemptions():
    path = pathlib.Path(sys.argv[2]) if mode == 'sync' else whitelist
    wanted = {struct.pack('=I', n.prefixlen) + n.network_address.packed for n in read_entries(path)}
    before = {fd: map_keys(fd) for fd in map(exemption_map, programs.values())}
    if mode == 'check':
        if any(keys != wanted for keys in before.values()):
            sys.exit('Белый список не совпадает с действующими фильтрами.')
    else:
        try:
            for fd, keys in before.items():
                replace_keys(fd, keys, wanted)
            if mode == 'sync':
                os.replace(path, whitelist)
        except BaseException:
            for fd, keys in before.items():
                replace_keys(fd, map_keys(fd), keys)
            raise
    print(f'Белый список: {len(wanted)} записей.')

if not any(q['kind'] == 'clsact' for q in queues):
    if mode == 'stop':
        sys.exit(0)
    if mode in ('check', 'sync') or any(q['kind'] == 'ingress' for q in queues):
        sys.exit(f'{dev}: clsact недоступен, чужие очереди не заменяются')
    if mode == 'apply':
        tc('qdisc', 'add', 'dev', dev, 'clsact')
    else:
        sys.exit(0)

present = {hook: attached(hook) for hook in sections}
if mode == 'stop':
    for hook in sections:
        detach(hook)
    sys.exit(0)
if mode == 'preflight':
    sys.exit(0)
added = []
try:
    for hook, section in sections.items():
        if mode == 'apply' and not present[hook]:
            tc('filter', 'add', 'dev', dev, hook, 'protocol', 'ip', 'pref', pref, 'handle', handle,
               'bpf', 'da', 'obj', str(obj), 'sec', section)
            added.append(hook)
        if attached(hook) != section:
            sys.exit(f'{dev} {hook}: фильтр не соответствует настройкам; повторите --only shaper с лимитом')
    if not all(programs.values()):
        sys.exit('tc не сообщил ID программ шейпера. Проверьте версию iproute2.')
    bpf = ct.CDLL('libbpf.so', use_errno=True)
    for name in ('bpf_prog_get_fd_by_id', 'bpf_map_get_fd_by_id', 'bpf_obj_get_info_by_fd',
                 'bpf_map_update_elem', 'bpf_map_delete_elem'):
        getattr(bpf, name).errcheck = checked
    sync_exemptions()
except BaseException:
    for hook in added:
        detach(hook)
    raise
print(f'Шейпер: {dev} · {address} · {ports} · на IPv4 ↓/↑ {rates} Мбит/с')
if quota != '0/0':
    mib, window = quota.split('/')
    speed, duration = penalty.split('/')
    print(f'После {mib} МиБ за {window} с: {speed} Мбит/с на {duration} с, отдельно в каждом направлении.')
print('Скачивание: fq + EDT.' if fq else 'Нет активной fq: для скачивания превышения отбрасываются.')
PY
}

shaper_unit() {
    cat <<EOF
# Managed by remna-install
[Unit]
Description=RemnaNode per-client IPv4 bandwidth limits
Wants=network-online.target
After=network-online.target remna-address.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/python3 -I $SHAPER_DIR/control apply
ExecStop=/usr/bin/python3 -I $SHAPER_DIR/control stop
[Install]
WantedBy=multi-user.target
EOF
}

shaper_status() {
    local dev address ports rest SHAPER_PORTS=''
    if [[ ! -e $SHAPER_DIR && ! -e $SHAPER_UNIT ]]; then log 'Шейпер выключен.'; return; fi
    select_shaper_ports
    read -r dev address ports rest < "$SHAPER_DIR/policy"
    [[ "$dev $address $ports" == "$(shaper_scope)" && -n $rest ]] || die 'Шейпер настроен для другой сети или портов.'
    if ! systemctl is-enabled --quiet remna-shaper.service || ! systemctl is-active --quiet remna-shaper.service; then
        die 'Служба remna-shaper не активна или не включена в автозапуск.'
    fi
    # The unchanged-policy fast path calls this function in an if condition.
    python3 -I "$SHAPER_DIR/control" check || return 1
    log "Порты шейпера: ${SHAPER_PORTS:-auto}"
}

load_shaper_limit() {
    local dev address ports extra
    [[ -f $SHAPER_DIR/policy ]] || die 'Сначала задайте скорость через --limit DL/UL вместе с --shaper-ports.'
    read -r dev address ports LIMIT QUOTA PENALTY extra < "$SHAPER_DIR/policy"
    [[ $dev == "$CLIENT_IFACE" && $address == "$CLIENT_IP" && -n $ports && -z $extra ]] || die 'Проверьте сохранённую политику шейпера.'
    if [[ $QUOTA == 0/0 && $PENALTY == 0/0 ]]; then QUOTA='' PENALTY=''; fi
    if [[ $LIMIT == off || $LIMIT == status ]] || ! valid_shaper; then die "$SHAPER_RULE"; fi
}

check_shaper_owner() {
    shaper_unit > "$WORK_DIR/remna-shaper.service"
    if [[ -L $SHAPER_UNIT || -L $SHAPER_DIR || ! -f $SHAPER_DIR/policy || ! -f $SHAPER_DIR/control ]] ||
        ! cmp -s "$WORK_DIR/remna-shaper.service" "$SHAPER_UNIT"; then
        die 'Служба шейпера изменена вручную. Не перезаписываю её.'
    fi
}

build_shaper() {
    if ! command -v clang >/dev/null || [[ ! -r /usr/include/bpf/bpf_helpers.h || ! -r /usr/include/linux/bpf.h ]]; then
        ensure_packages clang libbpf-dev linux-libc-dev
    fi
    python3 -I "$WORK_DIR/shaper/control" build
}

configure_shaper() (
    # EXIT may run after Bash has unwound the function's locals on errexit.
    # Keep the rollback state in this subshell, not in its function frame.
    unit=remna-shaper.service backup=$WORK_DIR/old-shaper previous=0
    local candidate=$WORK_DIR/shaper entries=$WORK_DIR/whitelist
    if [[ $LIMIT == status ]]; then shaper_status; return; fi
    if [[ -n $WHITELIST ]]; then
        render_shaper_control | python3 -I - edit "$WHITELIST_FILE" "$WHITELIST" "$WHITELIST_ENTRY" > "$entries"
        if [[ $WHITELIST == list ]]; then
            if [[ -s $entries ]]; then cat "$entries"; else log 'Белый список пуст.'; fi
            return
        fi
    fi
    if [[ -e $SHAPER_DIR || -L $SHAPER_DIR || -e $SHAPER_UNIT || -L $SHAPER_UNIT ]]; then
        check_shaper_owner
        previous=1
    else
        shaper_unit > "$WORK_DIR/$unit"
    fi
    if [[ -n $WHITELIST ]]; then
        if ((!previous)); then
            mv -fT "$entries" "$WHITELIST_FILE"
            ok 'Белый список сохранён. Будет применён при включении шейпера.'
            return
        fi
        if [[ -f $SHAPER_DIR/ports ]]; then
            python3 -I "$SHAPER_DIR/control" sync "$entries"
            return
        fi
        log 'Обновляю прежний шейпер с сохранением лимита. Счётчики начнутся заново.'
    fi
    if [[ -z $LIMIT ]]; then load_shaper_limit; fi
    if [[ $LIMIT == off ]]; then
        if ((previous)); then
            systemctl stop "$unit"
            python3 -I "$SHAPER_DIR/control" stop
            systemctl disable "$unit"
            mv -T "$SHAPER_DIR" "$backup"
            rm -- "$SHAPER_UNIT"
            systemctl daemon-reload
        fi
        ok 'Лимит снят. Корневая очередь и чужие фильтры не изменялись.'
        return
    fi
    valid_shaper || die "$SHAPER_RULE"
    [[ $(address_info "$CLIENT_IP") == "$CLIENT_IFACE "* && $(<"/sys/class/net/$CLIENT_IFACE/type") == 1 ]] ||
        die 'Нужен клиентский IPv4 на Ethernet-интерфейсе.'
    # IP replacement compiles the new policy before touching the network.
    if [[ $ONLY != replace-ip && $shaper_moved_for_edit == 0 ]]; then
        render_shaper "$candidate"
        if ((previous)) && diff -qr --exclude='*.o' "$candidate" "$SHAPER_DIR" >/dev/null && (shaper_status); then return; fi
        if ((!previous)) && systemctl cat "$unit" >/dev/null 2>&1; then die "Уже есть чужая служба $unit"; fi
        build_shaper
    fi
    if ((previous)); then
        python3 -I "$SHAPER_DIR/control" preflight
        systemctl stop "$unit"
        python3 -I "$SHAPER_DIR/control" stop
        mv -T "$SHAPER_DIR" "$backup"
    else
        python3 -I "$candidate/control" preflight
    fi
    trap 'set +e
          warn "Лимит не применён. Восстанавливаю прежнее состояние."
          systemctl stop "$unit" 2>/dev/null
          if [[ -d $SHAPER_DIR ]]; then mv -T "$SHAPER_DIR" "$WORK_DIR/failed-shaper"; fi
          if ((previous)); then
              mv -T "$backup" "$SHAPER_DIR" && systemctl enable --now "$unit" || warn "Не удалось восстановить $unit"
          else
              systemctl disable "$unit" 2>/dev/null
              rm -f -- "$SHAPER_UNIT"
              systemctl daemon-reload
          fi' EXIT
    mv -T "$candidate" "$SHAPER_DIR"
    if ((!previous)); then
        install -m 644 "$WORK_DIR/$unit" "$SHAPER_UNIT"
        systemctl daemon-reload
    fi
    systemctl enable --now "$unit"
    shaper_status
    if [[ -n $WHITELIST ]]; then python3 -I "$SHAPER_DIR/control" sync "$entries"; fi
    trap - EXIT
)

render_address_unit() {
    local action="ip address replace $CLIENT_IP/$CLIENT_PREFIX dev $IFACE" before=docker.service
    if ((WS)); then before="nginx.service $before"; fi
    # A separate NIC is configured by the OS. Never recreate its address on IP A's NIC.
    if [[ $CLIENT_IFACE != "$IFACE" ]]; then
        action="/bin/sh -ec 'ip -o -4 addr show dev $CLIENT_IFACE | grep -Fq \" inet $CLIENT_IP/$CLIENT_PREFIX \"'"
    fi
    cat <<EOF
[Unit]
Description=Client address for $NAME
Wants=network-online.target
After=network-online.target
Before=$before
[Service]
Type=oneshot
ExecStart=$action
EOF
    if [[ $WS == 0 && $CLIENT_IFACE != "$IFACE" ]]; then
        printf 'ExecStart=/bin/bash %s/reply-policy start %s %s\n' "$STATE_DIR" "$CLIENT_IP" "$CLIENT_IFACE"
        printf 'ExecStop=/bin/bash %s/reply-policy stop %s %s\n' "$STATE_DIR" "$CLIENT_IP" "$CLIENT_IFACE"
    fi
    cat <<'EOF'
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
}

# Xray merges the panel config first and then replaces matching outbound tags
# from XRAY_LOCATION_CONFDIR. A tail file never changes the default outbound.
render_local_outbounds() {
    local sep=''
    printf '{"outbounds":['
    if [[ -n $WARP_JSON ]]; then
        [[ -s $WARP_JSON ]] || die 'нет проверенного профиля WARP'
        cat -- "$WARP_JSON"
        sep=,
    fi
    if [[ -n $SOCKS_GATEWAY ]]; then
        validate_gateway "$SOCKS_GATEWAY"
        printf '%s{"tag":"psiphon-out","protocol":"socks","settings":{"address":"%s","port":1080}}' "$sep" "$SOCKS_GATEWAY"
    fi
    printf ']}\n'
}

# Nodes sharing a profile must use the same Xray listener ports. Optional
# outbounds stay blocked until the node supplies its local configuration.
render_profile() {
    cat <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [
    {
      "tag": "$WS_TAG", "listen": "0.0.0.0", "port": $WS_PORT, "protocol": "vless",
      "settings": {"clients": [], "decryption": "none"},
      "streamSettings": {
        "network": "ws", "security": "none", "wsSettings": {"path": "$WS_UPSTREAM"},
        "sockopt": {"tcpKeepAliveIdle": 60, "tcpKeepAliveInterval": 15}
      },
      "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true}
    },
    {
      "tag": "$TCP_TAG", "listen": "0.0.0.0", "port": $TCP_PORT, "protocol": "vless",
      "settings": {"clients": [], "decryption": "none"},
      "streamSettings": {
        "network": "tcp", "security": "none",
        "sockopt": {"tcpKeepAliveIdle": 60, "tcpKeepAliveInterval": 15}
      },
      "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true}
    }
  ],
  "outbounds": [
    {"tag": "DIRECT", "protocol": "freedom", "settings": {"domainStrategy": "UseIPv4"}},
    {"tag": "BLOCK", "protocol": "blackhole"},
    {"tag": "warp-out", "protocol": "blackhole"},
    {"tag": "psiphon-out", "protocol": "blackhole"}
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
    local network_note=''
    if [[ $NETWORK_MODE == single ]]; then
        network_note="Сеть: single — один IPv4 $MGMT_IP (API, вход и выход)"
    else
        network_note="Сеть: dual — IP A $MGMT_IP (панель / выход), IP B $CLIENT_IP (вход)"
    fi
    cat <<EOF
## Параметры для Remnawave

Нода: $NAME  |  Address: $MGMT_IP  |  Node port: $NODE_PORT
$network_note
SECRET_KEY хранится в $NODE_DIR/.env и в отчёт не выводится.
EOF
    if ((WS)); then
        cat <<EOF
Локальные порты: nginx HTTP $HTTP_PORT | Xray WS $WS_PORT | Xray TCP $TCP_PORT
Базовый профиль: $STATE_DIR/xray-profile.json (общий для нод с одинаковой парой WS/TCP)

| Параметр | WebSocket | TCP/TLS |
|---|---|---|
| Inbound | $WS_TAG | $TCP_TAG |
| Address | $WS_DOMAIN | $TCP_DOMAIN |
| Port | 443 | 443 |
| Security | TLS | TLS |
| SNI | $WS_DOMAIN | $TCP_DOMAIN |
| Host | $WS_DOMAIN | $TCP_DOMAIN |
| Path | $WS_PATH | Пусто |
| Fingerprint | firefox | firefox |
| ALPN | http/1.1 | Пусто |
| Flow | Пусто | Пусто |
| Allow insecure | Выкл. | Выкл. |
| Mux | Вкл. | Выкл. |

TLS завершается в nginx. В профиле Xray оба inbound имеют security=none,
порты $WS_PORT/$TCP_PORT и listen=0.0.0.0 ВНУТРИ контейнера.
Снаружи эти порты опубликованы только на 127.0.0.1.

Не заменяйте действующие правила маршрутизации базовым шаблоном.
Mux (WebSocket, Xray JSON):
{"enabled":true,"concurrency":8,"xudpConcurrency":16,"xudpProxyUDP443":"reject"}

По умолчанию — DIRECT (IP A). Правила для дополнительных выходов добавляйте
перед последним DIRECT. Без локального выхода его тег блокирует трафик.
EOF
    else
        printf 'Режим: RemnaNode без nginx. Входы и TLS настраиваются профилем панели.\n'
        if [[ $INBOUND_PORTS == host ]]; then
            printf 'Docker host: Xray слушает на самой VPS. За Caddy: listen=127.0.0.1; публично: listen=%s (env:REMNA_CLIENT_IP). Без listen вход открыт на всех IP!\n' "$CLIENT_IP"
        elif ((${#INBOUNDS[@]} + ${#LOCAL_INBOUNDS[@]})); then
            printf 'Клиентский IP: %s | Публикации Xray: %s\n' "$CLIENT_IP" "$INBOUND_PORTS"
            if ((${#LOCAL_INBOUNDS[@]})); then printf 'local: только на 127.0.0.1 хоста; в контейнере listen=0.0.0.0.\n'; fi
        else
            printf 'Опубликован только API. Клиентских портов нет.\n'
        fi
        printf 'Изменить публикации: --only ports --inbound-ports LIST (или none).\n'
    fi
    if [[ -n $WARP_JSON ]]; then printf 'warp-out: WireGuard, приватный ключ хранится только на VPS.\n'; fi
    if [[ -n $SOCKS_GATEWAY ]]; then printf 'psiphon-out: SOCKS5 %s:1080, правила только для TCP.\n' "$SOCKS_GATEWAY"; fi
    printf 'Повтор этапа: --only logs|warp|psiphon|optimize|xanmod|second-ip|replace-ip|routing|dns. После применения в панели: --check.\n'
}

# Only the automatic terminal report uses the frame. Keep --summary, --render
# and redirected output byte-for-byte identical to the saved Markdown.
summary_heading() {
    local title=$1
    printf '%s%s─ %s%s%s %s%s%s\n' "$UI_MINT" "${2:-├}" "$UI_BOLD" "$title" "$UI_RESET$UI_MINT" \
        "${rule:0:inside-${#title}-3}" "${3:-┤}" "$UI_RESET"
}

summary_row() {
    local label=$1 value=$2 color=${3:-} chunk space
    # Bash printf pads by byte. Measure plain text before adding ANSI codes.
    if (( ${#value} > inside - 18 )); then
        printf '│  %s%*s│\n' "$label" "$((inside - 2 - ${#label}))" ''
        label=''
    else
        printf -v space '%*s' "$((14 - ${#label}))" ''
        label=$label$space
    fi
    while :; do
        chunk=${value:0:inside-4}
        printf '│  %s%s%s%s%*s│\n' "$label" "$color" "$chunk" "$UI_RESET" \
            "$((inside - 2 - ${#label} - ${#chunk}))" ''
        (( ${#chunk} < ${#value} )) || break
        value=${value:${#chunk}}
    done
}

summary_outbound() {
    local title=$1 stage=$2 configured=$3 protocol=$4
    if [[ " ${FAILED[*]} " == *" $stage "* ]]; then
        summary_row "$title" "[!] --only $stage" "$UI_RED"
    elif [[ -z $configured ]]; then
        summary_row "$title" 'не настроен'
    elif [[ $stage == psiphon ]] && psiphon_unverified; then
        summary_row "$title" 'сохранён, не проверен'
    else
        case $OUTBOUND_STATE in
            active) summary_row "$title" "[OK] $protocol в Xray" "$UI_MINT" ;;
            waiting) summary_row "$title" 'сохранён, ждёт Xray' "$UI_AMBER" ;;
            saved) summary_row "$title" 'сохранён, не проверен' ;;
        esac
    fi
}

show_summary() {
    if (( ! UI_TTY )) || [[ ! -t 1 ]]; then
        cat "$STATE_DIR/panel-summary.md"
        return
    fi
    local LC_ALL=C.UTF-8 width inside rule kernel
    width=$(terminal_width)
    if ((width < 24)); then
        cat "$STATE_DIR/panel-summary.md"
        return
    fi
    # One spare column prevents an automatic newline on the right margin.
    inside=$(( (width > 77 ? 77 : width) - 3 ))
    printf -v rule '%*s' "$inside" ''
    rule=${rule// /─}
    printf '\n'
    summary_heading 'Сеть' '╭' '╮'
    summary_row 'Нода' "$NAME / $NETWORK_MODE" "$UI_BOLD"
    if [[ $NETWORK_MODE == dual ]]; then
        summary_row 'A  API, выход' "$MGMT_IP · $IFACE" "$UI_MINT"
        summary_row 'B  Клиенты' "$CLIENT_IP · $CLIENT_IFACE" "$UI_AMBER"
    else
        summary_row 'Общий IPv4' "$MGMT_IP · $IFACE" "$UI_MINT"
    fi

    summary_heading 'Порты'
    summary_row 'API' "$NODE_PORT/tcp"
    if ((WS)); then
        summary_row 'nginx' '80/tcp · 443/tcp'
        summary_row 'WebSocket' "$WS_DOMAIN" "$UI_BOLD"
        summary_row 'WS Path' "$WS_PATH" "$UI_AMBER"
        summary_row 'TCP/TLS' "$TCP_DOMAIN" "$UI_BOLD"
        summary_row 'localhost' "HTTP $HTTP_PORT · WS $WS_PORT · TCP $TCP_PORT"
    elif [[ $INBOUND_PORTS == host ]]; then
        summary_row 'Xray' 'host · listen из профиля' "$UI_AMBER"
        summary_row 'За Caddy' 'listen=127.0.0.1'
        summary_row 'Публично' "listen=$CLIENT_IP"
    elif ((${#INBOUNDS[@]} + ${#LOCAL_INBOUNDS[@]})); then
        summary_row 'Xray' "$INBOUND_PORTS" "$UI_AMBER"
        if ((${#LOCAL_INBOUNDS[@]})); then summary_row 'local:' 'только 127.0.0.1'; fi
    else
        summary_row 'Клиенты' 'нет, только API' "$UI_AMBER"
    fi

    summary_heading 'Компоненты'
    summary_outbound 'WARP' warp "$WARP_JSON" WireGuard
    summary_outbound 'Psiphon' psiphon "$SOCKS_GATEWAY" SOCKS5
    if [[ " ${FAILED[*]} " == *' shaper '* ]]; then
        summary_row 'Шейпер' '[!] --only shaper' "$UI_RED"
    elif [[ -f $SHAPER_DIR/policy ]]; then
        local rates
        read -r _ _ _ rates _ < "$SHAPER_DIR/policy"
        summary_row 'Лимит на IP' "$rates Мбит/с (DL/UL)"
    fi
    if [[ " ${FAILED[*]} " == *' optimize '* ]]; then
        summary_row 'Оптимизация' '[!] --only optimize' "$UI_RED"
    elif ((TUNED)); then
        summary_row 'Лимиты ноды' 'включены'
    fi
    if [[ -r /proc/sys/net/ipv4/tcp_congestion_control ]]; then
        summary_row 'TCP хоста' "$(< /proc/sys/net/ipv4/tcp_congestion_control)"
    fi
    if [[ -r /proc/swaps && $(< /proc/swaps) == *$'\n/dev/zram0'[[:space:]]* ]]; then
        summary_row 'ZRAM' 'активен'
    fi
    if [[ -r /proc/sys/kernel/osrelease ]]; then
        kernel=$(< /proc/sys/kernel/osrelease)
        summary_row 'Ядро сейчас' "$kernel"
        if [[ -s $STATE_DIR/xanmod.kernel && $(< "$STATE_DIR/xanmod.kernel") != "$kernel" ]]; then
            summary_row 'XanMod' 'установлен, не загружен' "$UI_AMBER"
        fi
    fi

    summary_heading 'Службы'
    summary_row 'RemnaNode' '[OK] слушает порт API' "$UI_MINT"
    if ((SERVICES_VERIFIED)); then
        summary_row 'Docker' '[OK] запущен' "$UI_MINT"
        if ((WS)); then
            summary_row 'nginx' '[OK] TLS проверен' "$UI_MINT"
            summary_row 'certbot.timer' '[OK] активен' "$UI_MINT"
        fi
    fi
    printf '%s╰%s╯%s\n' "$UI_MINT" "$rule" "$UI_RESET"
    printf '  %s--summary%s  Отчёт\n  %s--check%s    Проверка\n' "$UI_MINT" "$UI_RESET" "$UI_MINT" "$UI_RESET"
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

stage_nginx_hosts() {
    local target=$1
    render_http > "$target/http.conf"
    render_stream > "$target/stream.conf"
    if [[ $MODE == install ]]; then
        protect_config /etc/nginx/conf.d/remna-node.conf "$target/http.conf" "$WORK_DIR/before/http.conf"
        protect_config /etc/nginx/stream-conf.d/remna-node.conf "$target/stream.conf" "$WORK_DIR/before/stream.conf"
    fi
}

render_address_dependencies() {
    local target=$1
    if [[ $WS == 0 && $CLIENT_IFACE != "$IFACE" ]]; then render_reply_policy > "$target/reply-policy"; fi
    cat > "$target/address-dependency.conf" <<'UNIT'
[Unit]
Wants=remna-address.service
After=remna-address.service
UNIT
}

render_all() {
    local target=$1
    if [[ $MODE == render ]]; then
        mkdir -p -- "$(dirname -- "$target")"
        mkdir -m 700 -- "$target" || die '--render требует новую папку'
    fi
    if [[ $MODE == render ]]; then
        render_compose > "$target/compose.yaml"
        mkdir -p "$target/xray-local"
        if [[ $INBOUND_PORTS == host ]]; then render_api_bind > "$target/xray-local/bind-api.cjs"; fi
        render_local_outbounds > "$target/xray-local/$LOCAL_OUTBOUNDS"
        render_summary > "$target/panel-summary.md"
        settings > "$target/settings.conf"
        if [[ -n $LIMIT ]]; then
            render_shaper "$target/shaper"
            shaper_unit > "$target/remna-shaper.service"
        fi
    fi
    if [[ $NETWORK_MODE == dual ]]; then
        render_address_unit > "$target/remna-address.service"
        render_address_dependencies "$target"
    fi
    ((WS)) || return 0
    render_main_nginx http > "$target/nginx-http.conf"
    stage_nginx_hosts "$target"
    if [[ $MODE == render ]]; then
        render_main_nginx tls > "$target/nginx.conf"
        render_profile > "$target/xray-profile.json"
    fi
    render_site > "$target/index.html"
    cat > "$target/renew-nginx" <<'HOOK'
#!/bin/sh
set -e
/usr/sbin/nginx -t
systemctl reload nginx
HOOK
}

check_free_binding() {
    local address=$1 binding=$2 flag=-ltn sockets
    if [[ $binding == */udp ]]; then flag=-lun; fi
    sockets=$(ss -H "$flag" "sport = :${binding%/*}")
    if awk -v ip="$address" '{addr=$4; sub(/:[0-9]+$/, "", addr); if (addr==ip || addr=="*" || addr=="0.0.0.0" || addr=="[::]") busy=1} END {exit !busy}' <<< "$sockets"; then
        die "порт $binding на $address уже занят"
    fi
}

check_free_inbounds() {
    local item binding address
    local -a items
    [[ $INBOUND_PORTS != host && $INBOUND_PORTS != none ]] || return 0
    IFS=, read -r -a items <<< "$INBOUND_PORTS"
    for item in "${items[@]}"; do
        [[ ,${1:-}, != *,"$item",* ]] || continue
        address=$CLIENT_IP
        binding=${item#local:}
        if [[ $item != "$binding" ]]; then
            [[ $ONLY != second-ip && $ONLY != replace-ip ]] || continue
            address=127.0.0.1
        fi
        check_free_binding "$address" "$binding"
    done
}

check_clean_server() {
    local occupied
    if ((WS)); then
        [[ ! -L /var/www/$NAME && ! -L /var/www/$NAME/.well-known && ! -L /var/www/$NAME/.well-known/acme-challenge ]] || die 'нужен каталог сайта без символических ссылок'
    fi
    if [[ -s $STATE_DIR/settings.conf ]]; then return; fi
    if ((WS)); then
        [[ ! -e /var/www/$NAME ]] || die 'каталог сайта занят; выберите другое имя ноды'
        [[ ! -e /etc/nginx/nginx.conf && ! -L /etc/nginx/nginx.conf ]] || die 'на сервере уже есть nginx; используйте новый сервер'
    fi
    [[ ! -e $NODE_DIR && ! -e $STATE_DIR/panel-summary.md ]] || die 'на сервере уже есть remnanode; используйте новый сервер'
    if command -v docker >/dev/null && docker container inspect remnanode >/dev/null 2>&1; then
        die 'контейнер remnanode уже существует'
    fi
    if ((WS)); then
        occupied=$(ss -H -ltn "( sport = :80 or sport = :443 or sport = :$NODE_PORT or sport = :$HTTP_PORT or sport = :$WS_PORT or sport = :$TCP_PORT )")
    else
        if [[ $INBOUND_PORTS != host ]] && ip link show remna-node0 >/dev/null 2>&1; then die 'интерфейс remna-node0 уже занят'; fi
        check_free_inbounds
        occupied=$(ss -H -ltn "sport = :$NODE_PORT")
    fi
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

# RemnaNode 3.4.6 decodes a base64 JSON envelope. Reject a wrong clipboard
# value before saving it or recreating a container. RemnaNode verifies the certs.
valid_secret() {
    python3 -I -c '
import base64, json, sys
try:
    data = base64.b64decode(sys.stdin.buffer.read().removesuffix(b"\n"), altchars=b"-_", validate=True)
    payload = json.loads(data)
except (ValueError, RecursionError):
    sys.exit(1)
if not isinstance(payload, dict):
    sys.exit(1)
for field in ("caCertPem", "jwtPublicKey", "nodeCertPem", "nodeKeyPem"):
    pem = payload.get(field)
    if not isinstance(pem, str) or not pem.strip().startswith("-----BEGIN ") or not pem.strip().endswith("-----"):
        sys.exit(1)
' <<< "$1"
}

prepare_secret() {
    local secret
    [[ ! -L $NODE_DIR/.env ]] || die '.env не должен быть символической ссылкой'
    if [[ -n $SECRET_FILE ]]; then
        [[ -f $SECRET_FILE ]] || die 'файл SECRET_KEY не найден'
        if IFS= read -r -d '' secret < "$SECRET_FILE"; then die 'файл SECRET_KEY содержит нулевой байт'; fi
        if [[ $secret == *$'\r\n' ]]; then secret=${secret%$'\r\n'}; else secret=${secret%$'\n'}; fi
        valid_secret "$secret" || die 'файл должен содержать только значение SECRET_KEY из панели'
    else
        if [[ -s $NODE_DIR/.env ]]; then
            secret=$(sed -n 's/^SECRET_KEY=//p' "$NODE_DIR/.env")
            secret=${secret#\'}; secret=${secret%\'}
            if valid_secret "$secret"; then return; fi
            warn 'Сохранённый ключ не соответствует формату RemnaNode. Нужен новый SECRET_KEY.'
        fi
        ((NON_INTERACTIVE == 0)) || die 'нужен --secret-file с ключом из панели'
        if ! { exec 3<>/dev/tty; } 2>/dev/null; then die 'нет терминала для ввода SECRET_KEY; укажите --secret-file'; fi
        while :; do
            printf '  %sSECRET_KEY из панели%s (ввод виден, Ctrl+U — очистить)\n' "$UI_AMBER" "$UI_RESET" >&3
            IFS= read -er -p '  > ' secret <&3 2>&3 || die 'ввод ключа отменён'
            if valid_secret "$secret"; then break; fi
            warn 'Не распознан ключ RemnaNode. Вставьте только значение SECRET_KEY, без имени переменной и кавычек.'
        done
        exec 3>&-
    fi
    write_secret_env "$WORK_DIR/new.env" "$secret"
}

# A successful dig exit code alone also covers SERVFAIL and empty answers.
probe_resolver() {
    local answer
    answer=$(dig -r +time=3 +tries=1 +noall +comments +answer ${1:+"@$1"} github.com. A) || return 1
    [[ $answer == *'status: NOERROR,'* ]] &&
        awk '$3=="IN" && $4=="A" && $5!="0.0.0.0" {ok=1} END {exit !ok}' <<< "$answer"
}

probe_upstreams() {
    local server available=0
    for server in "$DNS_PRIMARY" "$DNS_SECONDARY"; do
        if probe_resolver "$server"; then
            ok "DNS $server: получен A-ответ"
            available=1
        else
            warn "DNS $server не вернул A-ответ. Проверьте доступ к DNS на VPS."
        fi
    done
    ((available))
}

# An active service alone does not prove it owns resolv.conf. Only configure
# a manager through its own interface; never replace its generated file.
resolver_backend() {
    local target owner=managed
    target=$(readlink -f /etc/resolv.conf) || die 'не удалось определить владельца /etc/resolv.conf'
    [[ -f $target && -r $target ]] || die 'нет доступного файла /etc/resolv.conf'
    case $target in
        /run/systemd/resolve/stub-resolv.conf|/usr/lib/systemd/resolv.conf|/run/systemd/resolve/resolv.conf)
            systemctl is-active --quiet systemd-resolved || die 'systemd-resolved не запущен'
            owner=resolved ;;
        /run/resolvconf/resolv.conf)
            if [[ -x /etc/resolvconf/update.d/libc ]] && resolvconf --updates-are-enabled 2>/dev/null; then
                owner=resolvconf
            fi ;;
        /etc/resolv.conf|/run/NetworkManager/resolv.conf)
            if systemctl is-active --quiet systemd-resolved && grep -Eq '^[[:space:]]*nameserver[[:space:]]+127\.0\.0\.53([[:space:]]|$)' "$target"; then
                owner=resolved
            elif grep -qi '^# Generated by NetworkManager' "$target"; then
                if systemctl is-active --quiet NetworkManager && command -v nmcli >/dev/null; then owner=NetworkManager; fi
            elif grep -qi '^# Generated by resolvconf' "$target"; then
                if [[ $(resolvconf --version 2>/dev/null) == openresolv\ * ]]; then owner=openresolv; fi
            elif grep -qi '^# Generated by dhcpcd' "$target"; then
                if [[ -d /run/dhcpcd/hook-state/resolv.conf ]]; then owner=dhcpcd; fi
            elif [[ $target == /etc/resolv.conf ]] && ! systemctl is-active --quiet NetworkManager resolvconf dhcpcd &&
                ! grep -Eqi '^[[:space:]]*#.*(NetworkManager|resolvconf|dhcpcd)' "$target"; then
                owner=static
            fi ;;
    esac
    printf '%s\n' "$owner"
}

resolver_order_ok() {
    awk -v first="$DNS_PRIMARY" -v second="$DNS_SECONDARY" '
        {sub(/[#;].*/, "")}
        $1=="nameserver" && n<2 {ns[++n]=$2}
        $1=="options" {for (i=2; i<=NF; i++) if ($i=="rotate") rotate=1}
        END {exit !(ns[1]==first && ns[2]==second && !rotate)}
    ' /etc/resolv.conf
}

verify_resolver() {
    local backend=$1 servers domains
    if [[ $backend == resolved ]]; then
        servers=$(LC_ALL=C resolvectl --no-pager dns)
        domains=$(LC_ALL=C resolvectl --no-pager domain)
        if ! grep -Fxq "Global: $DNS_PRIMARY $DNS_SECONDARY" <<< "$servers" ||
            ! awk '/^Global:/ && /(^| )~\.( |$)/ {root=1} /^Link / && /(^| )~\.( |$)/ {other=1} END {exit !root || other}' <<< "$domains"; then
            die 'Проверьте порядок глобальных DNS и маршрут ~. в resolvectl. Для настройки: --only dns.'
        fi
    fi
    if ! timeout 12 getent ahostsv4 github.com. >/dev/null || ! probe_resolver; then
        die 'Системный DNS не вернул IPv4 для github.com. Проверьте /etc/resolv.conf и доступ к DNS на VPS.'
    fi
    if [[ $backend != resolved || $(readlink -f /etc/resolv.conf) == /run/systemd/resolve/resolv.conf ]] && ! resolver_order_ok; then
        case $backend in
            managed) warn "DNS управляется извне. Оставляю текущие настройки; порядок $DNS_PRIMARY → $DNS_SECONDARY не подтверждён." ;;
            dhcpcd) warn 'dhcpcd применит приоритет DNS при следующем обновлении аренды. Не переподнимаю интерфейс.' ;;
            *) die 'Порядок DNS отличается от ожидаемого. Для настройки: --only dns.' ;;
        esac
        ok 'Текущий системный DNS разрешает github.com.'
        return
    fi
    ok "Системный DNS ($backend): $DNS_PRIMARY, резерв $DNS_SECONDARY; разрешение имён работает"
}

reload_resolver() {
    case $1 in
        resolved) systemctl restart systemd-resolved ;;
        NetworkManager) nmcli general reload conf,dns-rc ;;
        # The Debian libc hook creates a new, system-wide resolv.conf.
        resolvconf|openresolv) (umask 022; resolvconf -u) ;;
    esac
}

# EXIT handlers use their caller's local transaction state, like rollback_deploy.
rollback_dns() {
    local status=$1
    trap - EXIT
    set +e
    if ((added_hook)); then rm -f -- "$hook"; fi
    if ((changed)); then
        warn 'Ошибка DNS. Возвращаю прежние настройки.'
        if [[ -f $WORK_DIR/resolver.old ]]; then
            cp -p -- "$WORK_DIR/resolver.old" "$target" || warn "Восстановите $target из резервной копии"
        else
            rm -f -- "$target"
        fi
        reload_resolver "$backend" || warn "Проверьте настройки DNS ($backend) после отката."
    fi
    exit "$status"
}

system_dns() (
    local backend target=/etc/resolv.conf candidate=$WORK_DIR/resolver.new config
    local hook=/etc/dhcp/dhclient-enter-hooks.d/90-remna-dns
    local changed=0 added_hook=0
    backend=$(resolver_backend) || exit 1
    if ! probe_upstreams; then
        if [[ $backend == static || $backend == resolved ]]; then
            die 'Не отвечает ни один из двух DNS. Системные настройки не изменены.'
        fi
        backend=managed
    fi
    # A local cache or split DNS can serve private zones. Do not bypass it.
    if [[ $backend != static && $backend != resolved ]]; then
        if [[ $1 == check ]] || grep -Eq '^[[:space:]]*nameserver[[:space:]]+(127\.|::1([[:space:]]|$))|^[[:space:]]*options[[:space:]].*\<rotate\>' /etc/resolv.conf; then
            backend=managed
        fi
    fi
    if [[ $1 == check || $backend == managed ]]; then
        verify_resolver "$backend"
        exit 0
    fi
    case $backend in
    NetworkManager)
        target=/etc/NetworkManager/conf.d/90-remna-install.conf
        # Global DNS replaces connection-specific searches and options too.
        printf '[global-dns-domain-*]\nservers=%s,%s\n' "$DNS_PRIMARY" "$DNS_SECONDARY" > "$candidate"
        if [[ -L $target ]] || { [[ -e $target ]] && ! cmp -s "$target" "$candidate"; } ||
            grep -Eq '^[[:space:]]*(search|domain|options)[[:space:]]' /etc/resolv.conf ||
            ! config=$(NetworkManager --print-config 2>/dev/null) ||
            grep -Eq '^dns=(none|unmanaged|dnsmasq|systemd-resolved|dnsconfd)|^rc-manager=unmanaged' <<< "$config" ||
            { [[ ! -e $target ]] && grep -Eq '^\[global-dns' <<< "$config"; }; then
            verify_resolver managed
            exit 0
        fi
        (umask 022; mkdir -p /etc/NetworkManager/conf.d) ;;
    resolvconf|openresolv|dhcpcd)
        target=/etc/resolv.conf.head
        if [[ $backend == resolvconf ]]; then target=/etc/resolvconf/resolv.conf.d/head; fi
        # Keep package headers and administrator overrides. dhcpcd reads the
        # head on lease renewal; forcing a rebind would also reset routes.
        if [[ -L $target || ( -e $target && ! -f $target ) ]]; then
            verify_resolver managed
            exit 0
        fi
        if [[ -s $target ]] && grep -Eq '^[[:space:]]*[^#[:space:]]' "$target"; then
            if ! grep -Fxq '# remna-install' "$target"; then
                verify_resolver managed
                exit 0
            fi
            cp -- "$target" "$candidate"
        else
            {
                if [[ -s $target ]]; then awk '{print}' "$target"; fi
                printf '# remna-install\nnameserver %s\nnameserver %s\n' "$DNS_PRIMARY" "$DNS_SECONDARY"
            } > "$candidate"
        fi ;;
    resolved)
        # FallbackDNS is only used in the absence of DNS information. Both
        # upstreams belong to one ordered scope; ~. takes priority over DHCP.
        target=/etc/systemd/resolved.conf.d/90-remna-install.conf
        printf '[Resolve]\nDNS=\nDNS=%s %s\nFallbackDNS=\nDomains=~.\n' "$DNS_PRIMARY" "$DNS_SECONDARY" > "$candidate"
        install -d -m 755 /etc/systemd/resolved.conf.d
        protect_config "$target" "$candidate" ;;
    static)
        [[ -f $target && ! -L $target ]] || die 'ожидался обычный /etc/resolv.conf'
        {
            printf 'nameserver %s\nnameserver %s\n' "$DNS_PRIMARY" "$DNS_SECONDARY"
            awk '$1=="nameserver" {next} $1=="options" {
                line=""; for (i=2; i<=NF; i++) if ($i!="rotate") line=line " " $i
                if (line!="") print "options" line
                next
            } {print}' "$target"
        } > "$candidate"
        if [[ -x /sbin/dhclient-script && -d ${hook%/*} ]]; then
            printf '# Managed by remna-install; sourced by dhclient.\nif [ ! -L /etc/resolv.conf ]; then\n    new_domain_name_servers="%s %s"\nfi\n' "$DNS_PRIMARY" "$DNS_SECONDARY" > "$WORK_DIR/dns-hook"
            protect_config "$hook" "$WORK_DIR/dns-hook"
        fi ;;
    esac

    trap 'rollback_dns "$?"' EXIT
    if [[ -f $WORK_DIR/dns-hook && ! -e $hook ]]; then
        added_hook=1
        install -m 755 "$WORK_DIR/dns-hook" "$hook"
    fi
    if ! cmp -s "$candidate" "$target"; then
        if [[ -f $target ]]; then cp -p -- "$target" "$WORK_DIR/resolver.old"; fi
        if [[ $backend == static && ! -e $STATE_DIR/resolv.conf.original ]]; then
            install -m 600 "$target" "$STATE_DIR/resolv.conf.original"
        fi
        changed=1
        install -m 644 "$candidate" "$target"
        reload_resolver "$backend"
    elif [[ $backend != static && $backend != resolved ]] && ! resolver_order_ok; then
        reload_resolver "$backend"
    fi
    verify_resolver "$backend"
    trap - EXIT
)

# A failed probe returns the reason to the caller, not an exit from the wizard.
probe_domain_dns() {
    local domain=$1 type reply record records
    for type in A AAAA; do
        # +short hides SERVFAIL/NXDOMAIN; dig exits zero for both.
        if ! reply=$(dig -r +time=3 +tries=1 +noall +comments +answer "$domain" "$type"); then
            echo "DNS $domain $type: резолвер не ответил"
            return 1
        fi
        if [[ ! $reply =~ status:[[:space:]]+([A-Z0-9]+), ]]; then
            echo "DNS $domain $type: не удалось прочитать ответ резолвера"
            return 1
        fi
        if [[ ${BASH_REMATCH[1]} != NOERROR ]]; then
            echo "DNS $domain $type: ${BASH_REMATCH[1]}. Нужна A-запись на $CLIENT_IP и отсутствие AAAA."
            return 1
        fi
        records=$(awk -v type="$type" '$3=="IN" && $4==type {print $5}' <<< "$reply") || die 'не удалось разобрать записи DNS'
        if [[ $type == A ]]; then
            if [[ -z $records ]]; then
                echo "DNS $domain ещё не содержит A=$CLIENT_IP"
                return 1
            fi
            while IFS= read -r record; do
                if [[ $record != "$CLIENT_IP" ]]; then
                    echo "DNS $domain: A-запись $record не совпадает с ожидаемым $CLIENT_IP"
                    return 1
                fi
            done <<< "$records"
        elif [[ -n $records ]]; then
            echo "DNS $domain содержит AAAA; удалите AAAA для работы по IPv4."
            return 1
        fi
    done
}

check_domain_dns() {
    local key=$1 reason
    until reason=$(probe_domain_dns "${!key}"); do
        # Saved hostnames also identify the live certificate and nginx config.
        if [[ $MODE != install || $NON_INTERACTIVE == 1 || -e $STATE_DIR/settings.conf ]]; then
            die "$reason"
        fi
        warn "$reason"
        prompt "$key" "Новый домен ${key%_DOMAIN} или Enter для повтора" "${!key}"
    done
}

check_dns() {
    check_domain_dns WS_DOMAIN
    check_domain_dns TCP_DOMAIN
}

compose() { docker compose --project-name remna-node --project-directory "$NODE_DIR" --env-file "$NODE_DIR/.env" -f "$NODE_DIR/compose.yaml" "$@"; }

apt_install() (
    umask 022
    apt-get -o DPkg::Lock::Timeout=120 --no-remove --no-upgrade install -y "$@"
)

ensure_index() {
    if ((APT_READY == 0)); then
        log 'Обновление индексов пакетов и установка зависимостей'
        (umask 022; apt-get --error-on=any update -qq)
        APT_READY=1
    fi
}

ensure_packages() {
    ensure_index
    apt_install "$@"
}

package_available() {
    apt-cache show "$1" >/dev/null 2>&1
}

compose_package_v2() {
    local version
    version=$(apt-cache policy docker-compose 2>/dev/null | awk '$1=="Candidate:" {print $2}')
    [[ $version =~ ^[2-9]\. ]]
}

download_checked() {
    local url=$1 digest=$2 dest=$3 timeout=${4:-90}
    curl -qfsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time "$timeout" -o "$dest" "$url"
    printf '%s  %s\n' "$digest" "$dest" | sha256sum --status -c - || die 'SHA-256 загрузки не совпадает. Запуск запрещён.'
}

install_compose_binary() {
    log 'Установка Docker Compose v2 из официального релиза'
    download_checked "$COMPOSE_BINARY_URL" "$COMPOSE_BINARY_SHA256" "$WORK_DIR/docker-compose" 600
    install -d -m 755 /usr/libexec/docker/cli-plugins
    install -m 755 "$WORK_DIR/docker-compose" /usr/libexec/docker/cli-plugins/docker-compose
}

install_docker_stack() {
    local -a extra=()
    local had_docker=0
    if command -v docker >/dev/null 2>&1; then had_docker=1; fi
    if ((had_docker == 0)); then
        extra+=(docker.io)
        if package_available docker-cli; then extra+=(docker-cli); fi
        ensure_packages "${extra[@]}"
    fi
    command -v docker >/dev/null 2>&1 || die 'Docker CLI не найден после установки docker.io'
    if docker compose version >/dev/null 2>&1; then return; fi
    if ((had_docker)); then
        # Existing Docker CE/third-party CLI: do not replace its packages with docker.io.
        install_compose_binary
    else
        ensure_index
        if package_available docker-compose-v2; then
            ensure_packages docker-compose-v2
        elif package_available docker-compose && compose_package_v2; then
            ensure_packages docker-compose
        else
            install_compose_binary
        fi
    fi
    docker compose version >/dev/null 2>&1 || die 'Docker Compose v2 недоступен после установки'
}

# Read wgcf data, never execute a WireGuard profile or pass private keys in argv.
warp_outbound() {
    local line field value section='' private='' public='' v4='' v6='' peer='' host port
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line//[[:space:]]/}
        case $line in
            '[Interface]') [[ -z $section ]] || die 'повтор Interface'; section=interface; continue ;;
            '[Peer]') [[ $section == interface ]] || die 'ожидается один Peer'; section=peer; continue ;;
            ''|'#'*) continue ;;
        esac
        field=${line%%=*}; value=${line#*=}
        case $section:$field in
            interface:PrivateKey) private=$value ;;
            interface:Address) IFS=, read -r v4 v6 <<< "$value" ;;
            peer:PublicKey) public=$value ;;
            peer:Endpoint) peer=$value ;;
            interface:MTU|interface:DNS|peer:AllowedIPs|peer:PersistentKeepalive) ;;
            *) die 'ожидается WireGuard-профиль в формате wgcf' ;;
        esac
    done < "$1"
    [[ $private =~ ^[A-Za-z0-9+/]{43}=$ && $public =~ ^[A-Za-z0-9+/]{43}=$ ]] || die 'некорректные ключи WireGuard'
    if [[ $v4 != */32 ]] || ! valid_ipv4 "${v4%/32}"; then die 'нужен IPv4/32 из профиля wgcf'; fi
    if [[ -n $v6 ]]; then
        [[ $v6 =~ ^[a-fA-F0-9:]+/128$ && $v6 == *:* ]] || die 'некорректный IPv6 в профиле wgcf'
        v6=", \"$v6\""
    fi
    host=${peer%:*}; port=${peer##*:}
    if [[ $peer != *:* || ! $port =~ ^[1-9][0-9]{0,4}$ ]] || ((port > 65535)); then die 'некорректный порт WARP'; fi
    if [[ $host =~ ^[0-9.]+$ ]]; then valid_ipv4 "$host" || die 'некорректный IPv4 WARP'
    else valid_domain "$host" || die 'ожидается домен WARP или IPv4'; fi
    # Restrict peer DNS to the IPv4 egress, not the inner tunnel.
    cat <<EOF
{"tag": "warp-out", "protocol": "wireguard",
    "streamSettings": {"sockopt": {"domainStrategy": "ForceIPv4"}},
    "settings": {
      "noKernelTun": true, "mtu": 1280, "secretKey": "$private",
      "address": ["$v4"$v6],
      "peers": [{"publicKey": "$public", "endpoint": "$host:${2:-$port}", "keepAlive": 25}]
    }}
EOF
}

node_pid() {
    local pid
    pid=$(docker inspect -f '{{.State.Pid}}' remnanode) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    printf '%s\n' "$pid"
}

wait_listener() {
    local pid
    pid=$(node_pid) || return 1
    timeout "$2" nsenter -t "$pid" -n bash -c 'until [[ -n $(ss -H -ltn "sport = :$1") ]]; do sleep 0.25; done' _ "$1"
}

# Probe from the node network namespace, with no inherited proxy or bypass rules.
socks_fetch() {
    local pid
    pid=$(node_pid) || return 1
    nsenter -t "$pid" -n curl -qfsS --noproxy '' --socks5-hostname "$1" --connect-timeout 8 --max-time 20 "$2"
}

verify_warp() (
    local cid='' port probe=$WORK_DIR/warp-probe.json trace rc udp network=container:remnanode
    if [[ $INBOUND_PORTS == host ]]; then network=host; fi
    local -a attempts=('')
    # Cloudflare's documented WireGuard fallback ports. Never rewrite a supplied profile.
    if [[ -z $WARP_PROFILE && -n ${2:-} ]] && grep -Eq '^Endpoint[[:space:]]*=.*:2408[[:space:]]*$' "$2"; then
        attempts+=(500 1701 4500)
    fi
    port=$(shuf -i 32768-60999 -n 1)
    while port_selected "$port" || [[ -n $(ss -H -ltn "sport = :$port") ]]; do
        port=$(shuf -i 32768-60999 -n 1)
    done
    trap 'if [[ -n $cid ]]; then docker rm -f "$cid" >/dev/null; fi' EXIT
    for udp in "${attempts[@]}"; do
        if [[ -n $udp ]]; then
            log "WARP: проверка резервного порта UDP $udp"
            warp_outbound "$2" "$udp" > "$1"
        fi
        cat > "$probe" <<EOF
{"log":{"loglevel":"none"},
 "inbounds":[{"listen":"127.0.0.1","port":$port,"protocol":"socks","settings":{"auth":"noauth"}}],
 "outbounds":[$(<"$1")]}
EOF
        # The disposable Xray shares only the node's network, never its credentials.
        cid=$(docker run --rm -d --pull never --network "$network" --cap-drop ALL --read-only --log-driver none \
            --mount "type=bind,src=$probe,dst=/probe.json,readonly" --entrypoint /usr/bin/timeout \
            "$NODE_IMAGE" 45 /usr/local/bin/xray run -c /probe.json)
        wait_listener "$port" 8 || die 'не запустилась изолированная проверка WARP'
        if trace=$(socks_fetch "127.0.0.1:$port" https://www.cloudflare.com/cdn-cgi/trace); then
            grep -Exq 'warp=(on|plus)' <<< "$trace" || die 'Cloudflare ответил, но не подтвердил WARP через Xray'
            ok 'WARP: выход через WireGuard проверен из сети ноды'
            return 0
        else
            rc=$?
        fi
        ((rc == 28)) || die "ошибка curl $rc при проверке WARP через Xray"
        docker rm -f "$cid" >/dev/null
        cid=''
    done
    die 'Тайм-аут WARP через Xray. Проверьте DNS и исходящий UDP на VPS. Непроверенный профиль не активирован.'
)

install_warp() {
    local profile=$WARP_PROFILE candidate=$WORK_DIR/warp-out.json
    if [[ -n $profile && -s $STATE_DIR/warp-out.json ]]; then
        warn 'Импортируйте профиль только с уникальным для этой ноды ключом WireGuard.'
    fi
    if [[ -z $profile && -s $STATE_DIR/warp-out.json ]]; then
        log 'WARP уже настроен, использую прежний ключ без повторной регистрации.'
        return
    fi
    if [[ -z $profile ]]; then
        download_checked https://github.com/ViRb3/wgcf/releases/download/v2.3.1/wgcf_2.3.1_linux_amd64 \
            4fb7a136aa470ece11d17949c7db07b040ec9c604742dc8680bcf1889f85d0c8 "$WORK_DIR/wgcf"
        chmod 700 "$WORK_DIR/wgcf"
        local account=$STATE_DIR/wgcf-account.toml
        if [[ ! -s $account ]]; then
            timeout 60 "$WORK_DIR/wgcf" register --config "$account" --accept-tos >/dev/null 2>&1 ||
                die 'регистрация wgcf не удалась; можно указать --warp-profile FILE'
        fi
        chmod 600 "$account"
        profile=$WORK_DIR/wgcf-profile.conf
        timeout 60 "$WORK_DIR/wgcf" generate --config "$account" --profile "$profile" >/dev/null 2>&1 ||
            die 'wgcf не смог получить профиль для сохранённого аккаунта'
    fi
    warp_outbound "$profile" > "$candidate"
    if [[ -s $STATE_DIR/warp-out.json ]] && cmp -s "$candidate" "$STATE_DIR/warp-out.json"; then
        log 'Указанный профиль WARP уже используется.'
        return
    fi
    verify_warp "$candidate" "$profile"
    mv -f -- "$candidate" "$STATE_DIR/warp-out.json"
}

validate_gateway() {
    if [[ $INBOUND_PORTS == host ]]; then
        [[ $1 == 127.0.0.1 ]] || die 'в сети host Psiphon должен слушать только 127.0.0.1'
        return
    fi
    valid_ipv4 "$1" && [[ $1 =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.) && $1 != "$MGMT_IP" && $1 != "$CLIENT_IP" ]] ||
        die 'SOCKS5 разрешён только на частном IPv4 шлюза Docker, не на IP A/B'
}

node_gateway() {
    local gw dev
    if [[ $INBOUND_PORTS == host ]]; then printf '%s\n' 127.0.0.1; return; fi
    gw=$(docker inspect -f "{{(index .NetworkSettings.Networks \"${NAME}_exit\").Gateway}}" remnanode)
    validate_gateway "$gw"
    read -r dev _ <<< "$(address_info "$gw")"
    [[ -n $dev && $dev != "$IFACE" && -d /sys/class/net/$dev/bridge ]] || die 'шлюз сети ноды не на локальном мосту Docker'
    printf '%s\n' "$gw"
}

psiphon_watchdog_enabled() {
    # vps-psiphon supports an explicit --no-watchdog setting.
    [[ ! -f /etc/default/vps-psiphon ]] || ! grep -Fxq 'WATCHDOG=0' /etc/default/vps-psiphon
}

verify_psiphon() {
    local gateway=$1 observed listeners
    systemctl is-active --quiet vps-psiphon.service ||
        die 'Psiphon: не активна vps-psiphon.service. Проверьте systemctl status vps-psiphon.service.'
    if psiphon_watchdog_enabled; then
        systemctl is-active --quiet vps-psiphon-watchdog.timer ||
            die 'Psiphon: не активен vps-psiphon-watchdog.timer. Проверьте systemctl status vps-psiphon-watchdog.timer.'
    fi
    [[ $(node_gateway) == "$gateway" ]] || die 'Psiphon: шлюз изменился. Повторите --only psiphon и проверьте выход через --check.'
    listeners=$(ss -H -ltn 'sport = :1080' | awk '{print $4}')
    [[ -n $listeners ]] || die "Psiphon: нет слушателя SOCKS5 на $gateway:1080. Проверьте журнал vps-psiphon.service."
    [[ $listeners == "$gateway:1080" ]] || die "Psiphon: порт 1080 должен слушать только на $gateway. Проверьте BIND и ss -ltn."
    observed=$(socks_fetch "$gateway:1080" https://checkip.amazonaws.com) ||
        die "Psiphon: запрос к checkip.amazonaws.com из сети ноды через $gateway:1080 не прошёл (код $?). Проверьте туннель и DNS."
    valid_ipv4 "$observed" || die 'Psiphon: проверка через SOCKS5 не вернула IPv4.'
    [[ $observed != "$MGMT_IP" && $observed != "$CLIENT_IP" ]] || die 'Psiphon: выход через SOCKS5 совпал с IP A или B ноды.'
    if [[ $MODE != check ]]; then : > "$WORK_DIR/psiphon.verified"; fi
    ok "Psiphon: SOCKS5 $gateway:1080 проверен из сети ноды"
}

install_psiphon() {
    local gateway marker=$STATE_DIR/psiphon.managed file=/etc/default/vps-psiphon
    local image=swarupsengupta2007/psiphon@sha256:3cf186a38868eb89d23c6c53357565df935dd91a50dec1117e44fab29262aedc
    gateway=$(node_gateway)
    if [[ ! -e $marker ]]; then
        if [[ -e $file || -e /opt/vps-psiphon || -e /usr/local/sbin/vps-psiphon || -e /etc/systemd/system/vps-psiphon.service ]] ||
            docker inspect vps-psiphon >/dev/null 2>&1 || ip link show vps-psiphon >/dev/null 2>&1; then
            die 'найдена сторонняя установка vps-psiphon; она не будет заменена'
        fi
        [[ -z $(ip -4 rule show pref 5101) && -z $(ip -4 route show table all | grep -E ' table 5101( |$)' || :) ]] ||
            die 'таблица маршрутизации или приоритет 5101 уже заняты'
        [[ -z $(ss -H -ltn 'sport = :1080') ]] || die 'порт 1080 уже занят'
    fi
    [[ ! -L $marker && ! -L $file ]] || die 'Недопустимая символическая ссылка в настройках Psiphon.'
    if [[ -f $marker && -s $file && -x /usr/local/sbin/vps-psiphon-run ]] &&
       { ! psiphon_watchdog_enabled || [[ -f /etc/systemd/system/vps-psiphon-watchdog.timer ]]; }; then
        if ! grep -Fxq 'SOCKS_PORT=1080' "$file" || ! grep -Fxq 'PUBLISH_HTTP=0' "$file"; then
            die 'Изменены порты Psiphon. Ожидались SOCKS_PORT=1080 и PUBLISH_HTTP=0. Настройки не заменены.'
        fi
        if ! grep -Fxq "BIND=$gateway" "$file"; then
            if [[ -z $SOCKS_GATEWAY ]] || ! grep -Fxq "BIND=$SOCKS_GATEWAY" "$file"; then
                die 'Привязка Psiphon изменена вручную, проверьте BIND в /etc/default/vps-psiphon.'
            fi
            # Keep region, pool, watchdog and image settings across network changes.
            install -m 600 "$file" "$WORK_DIR/previous.psiphon"
            install -m 600 "$file" "$STATE_DIR/psiphon.previous"
            sed -i "s/^BIND=.*/BIND=$gateway/" "$file"
            systemctl restart vps-psiphon.service || die 'Psiphon: служба не запустилась после смены BIND.'
        fi
        systemctl enable --now vps-psiphon.service || die 'Psiphon: не удалось запустить vps-psiphon.service.'
        if psiphon_watchdog_enabled; then
            systemctl enable --now vps-psiphon-watchdog.timer || die 'Psiphon: не удалось включить vps-psiphon-watchdog.timer.'
        fi
        timeout 30 bash -c 'until ss -H -ltn "sport = :1080" | awk "{print \$4}" | grep -Fxq "$1:1080"; do sleep 1; done' _ "$gateway" || die 'Psiphon не открыл SOCKS5 на ожидаемом адресе'
    else
        [[ $ONLY != ports && -z $SOCKS_GATEWAY ]] || die 'Не найден управляемый Psiphon. Восстановите службу перед сменой сети.'
        download_checked https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/v1.9/psiphon_install.sh \
            e780c9a2e70950c8ee656a554555134fdee3ce399f15b7a27eff329d786f4c3e "$WORK_DIR/psiphon.sh"
        : > "$marker"
        # Upstream also creates a source-specific TUN. Xray uses only SOCKS.
        (umask 022; env -i HOME=/root PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
            bash "$WORK_DIR/psiphon.sh" --image "$image" --bind "$gateway" --socks-port 1080 --no-http --bulk-test-mb 0)
    fi
    verify_psiphon "$gateway"
    printf '%s\n' "$gateway" > "$WORK_DIR/gateway"
    mv -f "$WORK_DIR/gateway" "$STATE_DIR/psiphon.gateway"
}

load_components() {
    if [[ -e $STATE_DIR/node.images || -L $STATE_DIR/node.images ]]; then
        local image_re='^remnawave/node@sha256:[0-9a-f]{64}$' extra
        [[ -f $STATE_DIR/node.images && ! -L $STATE_DIR/node.images ]] &&
            read -r NODE_IMAGE PREVIOUS_IMAGE extra < "$STATE_DIR/node.images" &&
            [[ $NODE_IMAGE =~ $image_re && $PREVIOUS_IMAGE =~ $image_re && -z $extra ]] ||
            die 'повреждена фиксация образов в node.images'
    fi
    if [[ -s $STATE_DIR/warp-out.json ]]; then WARP_JSON=$STATE_DIR/warp-out.json; fi
    if [[ -s $STATE_DIR/psiphon.gateway ]]; then
        SOCKS_GATEWAY=$(<"$STATE_DIR/psiphon.gateway")
        validate_gateway "$SOCKS_GATEWAY"
    fi
    if [[ -e $STATE_DIR/limits.enabled ]]; then TUNED=1; fi
}

# Verify the owning process as well as the address. In host mode a port
# opened by some other service must never count as a healthy RemnaNode.
verify_host_api() {
    local owner listeners
    [[ $(docker inspect -f '{{.HostConfig.NetworkMode}}' remnanode) == host ]] || die 'Ожидалась сеть Docker host.'
    owner=$(docker top remnanode -eo pid,comm | awk '$2=="rw-node" || $2=="node" {print $1}')
    listeners=$(ss -H -ltnp "sport = :$NODE_PORT")
    awk -v addr="$MGMT_IP:$NODE_PORT" -v owners="$owner" '
        BEGIN {n=split(owners, pids)}
        {for (i=1; i<=n; i++) if (index($0, "pid=" pids[i] ",")) { if ($4 != addr) bad=1; else found=1 }}
        END {exit (!found || bad)}' <<< "$listeners" || die 'API RemnaNode должен слушать только IP A. Проверьте порт и версию ноды.'
}

# Inspect the Xray control plane inside the container: lsi also contains
# client data. Never pipe the full response or the API socket to the host.
check_host_inbounds() {
    docker exec -i -e PATH=/command:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin remnanode \
        /command/with-contenv node - "$CLIENT_IP" "$NODE_PORT" <<'JS' ||
const { spawnSync } = require('node:child_process');
const [client, api] = process.argv.slice(2);
const socket = process.env.XTLS_API_SOCKET_PATH;
if (!socket) process.exit(1);
const result = spawnSync('xray', ['api','lsi',`--server=unix-abstract:${socket}`,'--timeout=5'],
    {encoding:'utf8', timeout:7000, maxBuffer:64*1024*1024, stdio:['ignore','pipe','ignore']});
if (result.status !== 0) process.exit(1);
let data;
try { data = JSON.parse(result.stdout); } catch { process.exit(1); }
for (const {receiverSettings: receiver} of data.inbounds ?? []) {
    if (!receiver) process.exit(1);
    if (receiver.portList == null) continue; // Unix socket or TUN
    const ports = String(receiver.portList);
    if (!/^\d+(-\d+)?(,\d+(-\d+)?)*$/.test(ports)) process.exit(1);
    if (!['127.0.0.1','::1','[::1]','localhost',client].includes(receiver.listen)) {
        console.error(`Xray ${ports}: небезопасный listen. За Caddy укажите 127.0.0.1, для публичного входа — ${client}.`);
        process.exit(1);
    }
    for (const range of ports.split(',')) {
        const [first, last=first] = range.split('-').map(Number);
        if (first <= Number(api) && Number(api) <= last) process.exit(1);
    }
    console.log(`Xray: ${receiver.listen} · ${ports}`);
}
JS
        die 'Не подтверждены входы для сети host. Проверьте listen и порты профиля. Для wildcard за Caddy используйте local:ПОРТ/tcp в bridge.'
}

preflight_host_transition() {
    warn 'Docker host: каждый вход профиля станет слушать прямо на VPS. За Caddy нужен listen=127.0.0.1. Не используйте wildcard.'
    [[ $1 == true ]] || die 'Для перехода в host запустите Xray с профилем в bridge: до переключения нужно проверить listen входов.'
    check_host_inbounds
}

verify_publications() {
    if [[ $INBOUND_PORTS == host ]]; then verify_host_api; return; fi
    # Inspect actual bindings, not just the requested Compose configuration.
    docker inspect -f '{{json .NetworkSettings.Ports}}' remnanode | python3 -I -c '
import json, sys
api_ip, api_port, client_ip, *bindings = sys.argv[1:]
expected = {api_port+"/tcp": [{"HostIp": api_ip, "HostPort": api_port}]}
for item in bindings:
    local = item.startswith("local:")
    binding = item[6:] if local else item
    expected[binding] = [{"HostIp": "127.0.0.1" if local else client_ip, "HostPort": binding.split("/")[0]}]
actual = {k: v for k, v in json.load(sys.stdin).items() if v}
if actual != expected:
    sys.exit("Публикации контейнера не совпали с настройками. Проверьте docker port remnanode.")
' "$MGMT_IP" "$NODE_PORT" "$CLIENT_IP" "${INBOUNDS[@]}" "${LOCAL_INBOUNDS[@]/#/local:}"
}

verify_install() {
    local observed state port
    systemctl is-active --quiet docker
    if [[ $NETWORK_MODE == dual ]]; then
        systemctl is-active --quiet remna-address.service
        [[ $(address_info "$CLIENT_IP") == "$CLIENT_IFACE $CLIENT_PREFIX" ]] || die "Проверьте IP B на $CLIENT_IFACE"
        if [[ $CLIENT_IFACE != "$IFACE" ]]; then
            routing_plan check
            if (( ! WS )); then
                bash "$STATE_DIR/reply-policy" check "$CLIENT_IP" "$CLIENT_IFACE" || die 'проверьте маршрутизацию ответов Docker через IP B'
            fi
        fi
    fi
    state=$(docker inspect --format '{{.State.Running}}' remnanode)
    [[ $state == true ]] || die 'remnanode не запущен'
    if ((WS)); then
        nginx -t
        systemctl is-active --quiet nginx
        systemctl is-active --quiet certbot.timer
        [[ $(docker port remnanode "$NODE_PORT/tcp") == "$MGMT_IP:$NODE_PORT" ]] || die 'API должен быть опубликован только на IP A'
        for port in "$WS_PORT" "$TCP_PORT"; do
            [[ $(docker port remnanode "$port/tcp") == "127.0.0.1:$port" ]] || die "порт $port должен быть опубликован только на localhost"
        done
    else
        verify_publications
    fi
    wait_listener "$NODE_PORT" 30 ||
        die 'API RemnaNode не открыл порт в течение 30 секунд; проверьте SECRET_KEY и docker logs remnanode'
    # This checks the container network, not the host's default route.
    observed=$(docker exec remnanode sh -c 'wget -4 -q -T 10 -O - https://checkip.amazonaws.com')
    [[ $observed == "$MGMT_IP" ]] || die "egress контейнера: $observed; ожидался $MGMT_IP"
    if [[ $INBOUND_PORTS == host ]]; then
        local live
        live=$(docker exec remnanode /command/s6-svstat -o up,exitcode,signum /run/service/xray)
        case $live in
            'true '*) check_host_inbounds ;;
            'false 0 -1'|'false -1 -1') warn 'Xray ждёт профиль. До назначения проверьте listen всех входов.' ;;
            *) die 'Xray не запустился в сети host. Проверьте привязки и занятые порты.' ;;
        esac
    fi
    if ((WS)); then
        curl -q --noproxy '*' --fail --silent --show-error --max-time 10 \
            --resolve "$WS_DOMAIN:443:$CLIENT_IP" "https://$WS_DOMAIN/" > "$WORK_DIR/site-response.html"
        cmp -s "$WORK_DIR/site-response.html" "/var/www/$NAME/index.html" || die 'HTTPS ответил не сайтом этой ноды'
        timeout 10 openssl s_client -connect "$CLIENT_IP:443" -servername "$TCP_DOMAIN" \
            -verify_hostname "$TCP_DOMAIN" -verify_return_error -CApath /etc/ssl/certs -brief \
            </dev/null > "$WORK_DIR/tcp-tls.log" 2>&1 || die 'проверка сертификата TCP/TLS не прошла'
        ok "Проверено: nginx, TLS обоих доменов, API RemnaNode на порту $NODE_PORT, egress=$observed"
    else
        ok "Проверено: API RemnaNode на $MGMT_IP:$NODE_PORT, egress=$observed, публикации Xray: $INBOUND_PORTS"
    fi
    SERVICES_VERIFIED=1
}

verify_profile() {
    local dir=${2:-$LOCAL_CONFIG}
    if ((WS)); then
        docker exec -i remnanode xray run -test -format json -c stdin: -confdir "$dir" < "$1" >/dev/null 2>&1 ||
            die 'Xray не принял профиль с локальными выходами. Проверьте конфигурацию ноды.'
    else
        # Only the panel owns the inbounds. Validate the actual local tail in isolation.
        docker exec remnanode xray run -test -format json -confdir "$dir" >/dev/null 2>&1 ||
            die 'Xray не принял локальные выходы ноды.'
    fi
}

# An unrelated operation (notably --only warp) must not activate a saved SOCKS
# endpoint. Preserve an existing disk entry without creating or repairing one.
psiphon_unverified() {
    [[ -n $SOCKS_GATEWAY && ( ! -f $WORK_DIR/psiphon.verified || " ${FAILED[*]} " == *' psiphon '* ) ]]
}

# Stage inside the mounted directory. Xray scans only its top level, so a failed
# validation never publishes a partial config or replaces the active exits.
sync_local_outbounds() (
    local dir=$NODE_DIR/xray-local stage
    stage=$(mktemp -d "$dir/.check.XXXXXXXX")
    trap 'rm -rf -- "$stage"' EXIT
    if psiphon_unverified; then
        if [[ -f $dir/$LOCAL_OUTBOUNDS ]]; then
            SOCKS_GATEWAY=$(python3 -I -c '
import json, sys
try:
    with open(sys.argv[1]) as f:
        saved = json.load(f)["outbounds"]
    prior = [o for o in saved if o["tag"] == "psiphon-out"]
except (ValueError, TypeError, KeyError):
    sys.exit("Не удалось прочитать прежние выходы Xray. Файл не изменён.")
if prior:
    if prior != [{"tag":"psiphon-out", "protocol":"socks", "settings":{"address":sys.argv[2],"port":1080}}]:
        sys.exit("Прежний psiphon-out отличается от сохранённой привязки. Файл не изменён.")
    print(sys.argv[2])' "$dir/$LOCAL_OUTBOUNDS" "$SOCKS_GATEWAY")
        else
            SOCKS_GATEWAY=''
        fi
    fi
    render_local_outbounds > "$stage/$LOCAL_OUTBOUNDS"
    if cmp -s "$stage/$LOCAL_OUTBOUNDS" "$dir/$LOCAL_OUTBOUNDS"; then
        verify_profile "$1"
    else
        verify_profile "$1" "$LOCAL_CONFIG/${stage##*/}"
        if [[ -f $dir/$LOCAL_OUTBOUNDS ]]; then
            install -m 600 "$dir/$LOCAL_OUTBOUNDS" "$WORK_DIR/previous.outbounds"
        else
            : > "$WORK_DIR/added.outbounds"
        fi
        mv -f "$stage/$LOCAL_OUTBOUNDS" "$dir/$LOCAL_OUTBOUNDS"
        log 'Локальные выходы сохранены на VPS.'
    fi
)

# RemnaNode may start Xray before the tail file exists. Reconcile even when
# the file is unchanged: a previous run may have only published it to disk.
reconcile_outbounds() {
    local action=$1 state repair=off
    [[ -n $WARP_JSON || -n $SOCKS_GATEWAY ]] || return 0
    if [[ $action == apply ]]; then
        if psiphon_unverified; then
            [[ -n $WARP_JSON ]] || return 0
            repair=skip
        elif [[ -n $SOCKS_GATEWAY && -f $STATE_DIR/psiphon.managed ]]; then
            repair=local
            if ((REPLACE_PSIPHON)); then repair=replace; fi
        fi
        state=$(docker exec remnanode /command/s6-svstat -o up,exitcode,signum /run/service/xray)
        case $state in
            'true '*) ;;
            'false 0 -1'|'false -1 -1')
                OUTBOUND_STATE=waiting
                log 'Xray не запущен. Выходы загрузятся при старте с профилем панели. Затем выполните --check.'
                return ;;
            *) die "Xray не работает (s6: $state). Проверьте профиль и журнал RemnaNode." ;;
        esac
    fi

    # Keep the API socket, lso response and WireGuard keys inside the container.
    # The pinned Xray rejects routes to a missing tag during rmo -> ado, never DIRECT.
    docker exec -i -e PATH=/command:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin remnanode \
        /command/with-contenv node - "$action" "$LOCAL_CONFIG/$LOCAL_OUTBOUNDS" "$repair" <<'JS' ||
const { spawnSync } = require('node:child_process');
const { readFileSync } = require('node:fs');
const [action, file, repair] = process.argv.slice(2);
const socket = process.env.XTLS_API_SOCKET_PATH;
if (!socket) process.exit(1);

function api(command, args = [], input) {
    return spawnSync('xray', ['api', command, `--server=unix-abstract:${socket}`, '--timeout=5', ...args],
        { input, encoding: 'utf8', timeout: 7000, stdio: ['pipe', 'pipe', 'ignore'] });
}
function outbounds(json) {
    // JSON.parse errors can contain part of the input. Never print it.
    let data;
    try { data = JSON.parse(json); } catch { process.exit(1); }
    if (!Array.isArray(data?.outbounds)) process.exit(1);
    return data.outbounds;
}
function list() {
    const result = api('lso');
    if (result.status !== 0) {
        console.error('Не удалось прочитать список выходов через локальный API Xray.');
        process.exit(1);
    }
    return new Map(outbounds(result.stdout).map(o => [o.tag, o.proxySettings]));
}
function update(command, outbound) {
    return api(command, ['stdin:'], JSON.stringify({outbounds: [outbound]})).status === 0;
}
function socksServer(active) {
    if (active?._TypedMessage_ !== 'xray.proxy.socks.ClientConfig') return;
    const server = active.server;
    if (!Array.isArray(server)) return server;
    if (server.length === 1) return server[0];
}
function localSocks(active) {
    const server = socksServer(active);
    if (!server || server.user || server.port !== 1080) return false;
    const ip = server.address;
    return ip === 'localhost' || ip === '127.0.0.1' || (require('node:net').isIPv4(ip) &&
        /^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)/.test(ip));
}
function matches({tag, settings}, active) {
    if (tag === 'psiphon-out') {
        const server = socksServer(active);
        return server?.address === settings.address && server.port === settings.port && !server.user;
    }
    // Xray returns WireGuard keys in hex, wgcf supplies base64.
    const hex = key => Buffer.from(key, 'base64').toString('hex');
    return active?._TypedMessage_ === 'xray.proxy.wireguard.DeviceConfig' &&
        active.secretKey === hex(settings.secretKey) && active.mtu === settings.mtu &&
        active.noKernelTun === settings.noKernelTun && active.peers?.length === 1 &&
        active.peers[0].publicKey === hex(settings.peers[0].publicKey) &&
        active.peers[0].endpoint === settings.peers[0].endpoint &&
        active.peers[0].keepAlive === String(settings.peers[0].keepAlive) &&
        active.endpoint?.length === settings.address.length &&
        settings.address.every((ip, i) => active.endpoint[i] === ip);
}

const wanted = outbounds(readFileSync(file, 'utf8')).filter(o => repair !== 'skip' || o.tag !== 'psiphon-out');
let live = list();
let changed = false;
for (const outbound of wanted) {
    const {tag, protocol} = outbound;
    if (!(tag === 'warp-out' && protocol === 'wireguard' || tag === 'psiphon-out' && protocol === 'socks')) process.exit(1);
    if (action !== 'apply') continue;
    const active = live.get(tag);
    if (matches(outbound, active)) continue;
    if (live.has(tag) && active?._TypedMessage_ !== 'xray.proxy.blackhole.Config') {
        // Never evict WireGuard. Only repair a verified local SOCKS endpoint
        // or an explicitly selected conflict; do not print handler secrets.
        if (tag !== 'psiphon-out' || !(repair === 'replace' || (repair === 'local' && localSocks(active)))) continue;
        console.log('Xray: заменяю устаревший psiphon-out проверенным локальным SOCKS5.');
    }
    changed = true;
    // A timeout does not imply failure. Do not overwrite a concurrent handler.
    if (live.has(tag) && !update('rmo', {tag}) && list().has(tag)) continue;
    if (!update('ado', outbound) && !list().has(tag)) {
        if (!update('ado', {tag, protocol: 'blackhole'})) console.error(`${tag}: проверяю состояние после ошибки загрузки.`);
    }
}
if (changed) live = list();
for (const outbound of wanted) {
    const {tag, protocol} = outbound;
    const active = live.get(tag);
    if (matches(outbound, active)) {
        console.log(`Xray: ${tag} → ${protocol} (активен)`);
    } else {
        let hint = `Повторите --only ${tag.split('-')[0]}.`;
        if (active && active._TypedMessage_ !== 'xray.proxy.blackhole.Config') {
            if (tag === 'psiphon-out') {
                hint = localSocks(active) ? 'Устаревший адрес SOCKS. Выполните --only psiphon.' :
                    'Конфликт обработчика. Если тег предназначен для локального SOCKS, выполните --only psiphon --replace-psiphon.';
            } else hint = 'Другой действующий выход не заменён. Сверьте настройки и перезапустите Xray из панели.';
        }
        console.error(`Xray: ${tag} не соответствует локальной конфигурации. ${hint}`);
        process.exitCode = 1;
    }
}
JS
        die 'Не удалось подтвердить локальные выходы работающего Xray. Проверьте профиль и журнал RemnaNode.'
    OUTBOUND_STATE=active
}

save_panel() {
    local profile=$WORK_DIR/xray-profile.json report=$WORK_DIR/panel-summary.md
    render_summary > "$report"
    if ((WS)); then
        render_profile > "$profile"
        if [[ -s $STATE_DIR/xray-profile.json ]] && ! cmp -s "$profile" "$STATE_DIR/xray-profile.json"; then
            install -m 600 "$STATE_DIR/xray-profile.json" "$WORK_DIR/previous.profile"
            install -m 600 "$WORK_DIR/previous.profile" "$STATE_DIR/xray-profile.previous.json"
        fi
    fi
    sync_local_outbounds "$profile"
    if [[ $ONLY == profile ]]; then migrate_http; fi
    if ((WS)); then mv -f "$profile" "$STATE_DIR/xray-profile.json"; fi
    mv -f "$report" "$STATE_DIR/panel-summary.md"
}

# /etc/os-release sets NAME as well; keep its values local so the panel node name is intact.
require_platform() {
    local os_id os_version os_codename os_name fields major minor
    [[ $(dpkg --print-architecture) == amd64 ]] || die 'поддерживается только amd64: Debian 12/13 или Ubuntu 22.04+'
    fields=$(
        # Load only the four fields needed for the platform check.
        # shellcheck source=/dev/null
        . /etc/os-release
        printf '%s\n' "$ID" "$VERSION_ID" "${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}" "${PRETTY_NAME:-$ID $VERSION_ID}"
    )
    {
        IFS= read -r os_id
        IFS= read -r os_version
        IFS= read -r os_codename
        IFS= read -r os_name
    } <<< "$fields"
    case $os_id in
        debian)
            [[ $os_version == 12 || $os_version == 13 ]] ||
                die "поддерживаются Debian 12 и 13, Ubuntu 22.04+ amd64 (обнаружено: $os_name)"
            ;;
        ubuntu)
            [[ $os_version =~ ^([0-9]{2})\.([0-9]{2})$ ]] || die "не удалось определить версию Ubuntu: $os_version"
            major=$((10#${BASH_REMATCH[1]}))
            minor=$((10#${BASH_REMATCH[2]}))
            ((major > 22 || (major == 22 && minor >= 4))) ||
                die "поддерживается Ubuntu 22.04 и новее (обнаружено: $os_name)"
            ;;
        *) die "поддерживаются Debian 12/13 и Ubuntu 22.04+ amd64 (обнаружено: $os_name)" ;;
    esac
    OS_CODENAME=$os_codename
    OS_NAME=$os_name
}

open_session() {
    [[ $OSTYPE == linux* ]] || die 'запускайте установку и диагностику на VPS с Debian 12/13 или Ubuntu 22.04+ amd64. Для просмотра используйте --help.'
    [[ $EUID -eq 0 ]] || die 'запустите от root'
    require_platform
    if ! command -v ip >/dev/null || ! command -v ss >/dev/null; then die 'нужен пакет iproute2'; fi
    [[ -d /run/systemd/system ]] || die 'для управления службами нужен systemd'
    exec 9>/run/remna-install.lock
    flock -n 9 || die 'другой экземпляр установщика уже работает'
    unset SECRET_KEY DOCKER_CONTEXT
    export DEBIAN_FRONTEND=noninteractive DOCKER_HOST=unix:///var/run/docker.sock
    [[ ! -L $STATE_DIR && ! -L $NODE_DIR ]] || die 'служебные каталоги не должны быть символическими ссылками'
    [[ ! -L $NODE_DIR/.env && ( ! -e $NODE_DIR/.env || -f $NODE_DIR/.env ) ]] || die 'нужен обычный файл .env'
    if [[ $ONLY == ip-monitor ]]; then
        if [[ $MONITOR_ACTION == on ]]; then
            load_settings "$STATE_DIR/settings.conf"
            validate_settings
        fi
        WORK_DIR=$(mktemp -d)
        return
    fi
    if [[ -e $STATE_DIR/settings.conf || -L $STATE_DIR/settings.conf ]]; then
        load_settings "$STATE_DIR/settings.conf"
        load_components
    fi
    if ((EDIT_INSTALL)); then
        [[ -t 1 ]] || die 'Для редактирования параметров нужен терминал.'
        [[ -s $STATE_DIR/panel-summary.md && -s $STATE_DIR/settings.conf && -s $NODE_DIR/compose.yaml && -s $NODE_DIR/.env ]] ||
            die 'Для изменения параметров нужна завершённая установка.'
        validate_settings
        local key
        for key in "${SETTING_KEYS[@]}"; do
            prior[$key]=${!key}
            if [[ $key != WS ]]; then printf -v "$key" '%s' ''; fi
        done
        INBOUNDS=() LOCAL_INBOUNDS=()
        log 'Enter сохраняет предложенное значение. Режим nginx / свой Xray и ключ ноды сохраняются.'
    fi
    if [[ $MODE != install ]]; then
        [[ -s $STATE_DIR/settings.conf && -s $STATE_DIR/panel-summary.md && ( $WS == 0 || -s $STATE_DIR/xray-profile.json ) && -s $NODE_DIR/compose.yaml && -s $NODE_DIR/.env ]] ||
            die 'нужна завершённая установка этим скриптом'
        validate_settings
        if [[ $WS == 0 && ( $MODE == check-tcp || $ONLY == profile ) ]]; then
            die 'эта команда предназначена для WS/TCP с nginx. Без nginx используйте --check и свой профиль панели.'
        fi
        [[ $ONLY != ports || $WS == 0 ]] || die '--only ports доступен на нодах без nginx (--no-ws)'
        section "$NAME  /  ${ONLY:-$MODE}  /  $NETWORK_MODE"
        if [[ $MODE == check-tcp ]]; then return; fi
        WORK_DIR=$(mktemp -d "$STATE_DIR/work.XXXXXXXX")
        return
    fi
    wizard_header
    collect_settings
    validate_settings
    if [[ -n $LIMIT ]]; then select_shaper_ports; fi
    check_clean_server

    if ((!EDIT_INSTALL)); then install -d -m 700 "$STATE_DIR"; fi
    WORK_DIR=$(mktemp -d "$STATE_DIR/work.XXXXXXXX")
}

install_dependencies() {
    local -a packages=()
    if [[ $MODE == install ]]; then
        packages+=(ca-certificates curl)
        if ((WS)); then packages+=(openssl nginx libnginx-mod-stream certbot); else packages+=(iptables); fi
    fi
    if ((OPTIMIZE)); then packages+=(procps util-linux iproute2); fi
    if [[ $MODE == install ]] || { [[ $ONLY == logs || $ONLY == profile || $ONLY == optimize ]] && ! command -v logrotate >/dev/null; }; then
        packages+=(logrotate)
    fi
    if [[ $MODE == install ]] || ((OPTIMIZE || PSIPHON)); then packages+=(kmod); fi
    if ((${#packages[@]})); then
        PHASE=packages
        ensure_packages "${packages[@]}"
    fi
    if [[ $MODE == install ]]; then
        PHASE=packages
        install_docker_stack
    fi
}

# Accept the previous generated version on a limits upgrade, never a hand edit.
protect_config() {
    local current=$1 candidate=$2 alt
    shift 2
    [[ ! -L $current && ! -L $current.new ]] || die "символическая ссылка вместо управляемого файла $current или $current.new"
    if [[ ! -e $current ]] || cmp -s "$current" "$candidate"; then return; fi
    for alt in "$@"; do
        if [[ -n $alt && -f $alt ]] && cmp -s "$current" "$alt"; then return; fi
    done
    install -m 600 "$candidate" "$current.new"
    die "$current изменён вручную. Сравните с $current.new и повторите установку."
}

prepare_compose() {
    local current=$NODE_DIR/compose.yaml candidate=$WORK_DIR/compose.yaml
    local current_tuned=$TUNED tuned
    local -a variants=()
    render_compose > "$candidate"
    [[ ! -L $current ]] || die 'compose.yaml не должен быть символической ссылкой'
    if [[ ! -e $current ]] || cmp -s "$current" "$candidate"; then return; fi
    for tuned in 0 1; do
        TUNED=$tuned
        render_compose > "$WORK_DIR/compose-$tuned.yaml"
        variants+=("$WORK_DIR/compose-$tuned.yaml")
        TUNED=$current_tuned
    done
    for tuned in 0 1; do
        TUNED=$tuned
        render_compose before-shared > "$WORK_DIR/compose-old-$tuned.yaml"
        variants+=("$WORK_DIR/compose-old-$tuned.yaml")
        TUNED=$current_tuned
    done
    TUNED=$current_tuned
    # Preserve a previous generated layout during resume, but reject manual edits.
    protect_config "$current" "$candidate" "${variants[@]}" "$WORK_DIR/before/compose.yaml"
}

prepare_limits() {
    local current_tuned mode tuned stock
    local -a variants=()
    if ((OPTIMIZE && ! TUNED)); then
        if ((WS)); then render_main_nginx tls > "$WORK_DIR/old-nginx.conf"; fi
        TUNED=1
    fi
    prepare_compose
    ((WS)) || return 0
    current_tuned=$TUNED
    render_main_nginx tls > "$WORK_DIR/nginx.conf"
    if [[ -s $STATE_DIR/panel-summary.md ]]; then
        # Accept both generated TLS variants to recover from an earlier interrupted limits update.
        for tuned in 0 1; do
            TUNED=$tuned
            render_main_nginx tls > "$WORK_DIR/retry-tls-$tuned.conf"
            variants+=("$WORK_DIR/retry-tls-$tuned.conf")
        done
        TUNED=$current_tuned
        protect_config /etc/nginx/nginx.conf "$WORK_DIR/nginx.conf" "${variants[@]}"
    elif [[ -e /etc/nginx/nginx.conf || -L /etc/nginx/nginx.conf ]]; then
        stock=$(dpkg-query -W -f='${Conffiles}' nginx-common | awk '$1=="/etc/nginx/nginx.conf"{print $2}')
        if [[ -n $stock && ! -L /etc/nginx/nginx.conf ]] && printf '%s  /etc/nginx/nginx.conf\n' "$stock" | md5sum --status -c -; then
            TUNED=$current_tuned
            return
        fi
        # An interrupted first install can leave either the HTTP-only or TLS main config on disk.
        for mode in http tls; do
            for tuned in 0 1; do
                TUNED=$tuned
                render_main_nginx "$mode" > "$WORK_DIR/retry-$mode-$tuned.conf"
                variants+=("$WORK_DIR/retry-$mode-$tuned.conf")
            done
        done
        TUNED=$current_tuned
        protect_config /etc/nginx/nginx.conf "$WORK_DIR/nginx.conf" "${variants[@]}"
    fi
}

# A panel profile can request file logging even when the local profile uses stderr.
# Give Xray its own private, rotated directory, not access to the host's /var/log.
prepare_node_logs() {
    local policy=$WORK_DIR/remna-node-logs
    [[ ! -L $NODE_DIR/logs ]] || die 'каталог логов ноды не должен быть символической ссылкой'
    install -d -m 700 "$NODE_DIR/logs"
    cat > "$policy" <<EOF
# Managed by remna-install
$NODE_DIR/logs/*.log {
    daily
    maxsize 10M
    rotate 3
    compress
    missingok
    notifempty
    copytruncate
}
EOF
    logrotate -d "$policy" > "$WORK_DIR/logrotate-check" 2>&1 || die 'ошибка проверки ротации журналов Xray'
    managed_dropin "$policy" /etc/logrotate.d/remna-node-logs
    systemctl enable --now logrotate.timer
}

check_node_logs() {
    local source
    source=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/log/remnanode"}}{{.Source}}{{end}}{{end}}' remnanode)
    [[ $source == "$NODE_DIR/logs" ]] || die 'нет постоянного каталога /var/log/remnanode. Запустите --only logs.'
    docker exec remnanode sh -ec '
        cd /var/log/remnanode
        test -w .
        for file in access.log error.log; do
            if [ -e "$file" ]; then test -f "$file" && test -w "$file" || exit 1; fi
        done
    ' || die 'Xray не может писать в /var/log/remnanode. Проверьте права на каталог и файлы.'
}

check_local_mount() {
    local mounts
    mounts=$(docker inspect -f '{{json .Mounts}}' remnanode) ||
        die 'не удалось проверить mount-точки RemnaNode'
    if [[ $mounts == \[* ]]; then
        python3 -I - "$mounts" "$NODE_DIR/xray-local" "$LOCAL_CONFIG" <<'PY' ||
import json, sys
try:
    mounts = json.loads(sys.argv[1])
except ValueError:
    sys.exit(1)
if not isinstance(mounts, list) or not any(
    isinstance(item, dict)
    and item.get("Source") == sys.argv[2]
    and item.get("Destination") == sys.argv[3]
    and item.get("RW") is False
    for item in mounts
):
    sys.exit(1)
PY
            die 'каталог локальных выходов не смонтирован в RemnaNode в режиме только чтения'
    fi
    docker exec remnanode sh -ec 'test "$XRAY_LOCATION_CONFDIR" = "$1" && test -d "$1"' _ "$LOCAL_CONFIG" ||
        die 'каталог локальных выходов недоступен в RemnaNode'
}

restore_file() {
    local source=$1 destination=$2 mode=$3
    [[ -s $source ]] || return 0
    if install -m "$mode" "$source" "$destination"; then return 0; fi
    warn "Не удалось восстановить $destination. Проверьте файл вручную."
    return 1
}

# Only restore files saved by this attempt, never an older backup from STATE_DIR.
rollback_deploy() {
    local rc=$1 restored_nginx=0
    if ((rc == 0)); then return 0; fi
    if [[ -e $WORK_DIR/rollback.done ]]; then exit "$rc"; fi
    : > "$WORK_DIR/rollback.done" 2>/dev/null || true
    set +e
    warn 'Новая конфигурация не прошла проверку. Восстанавливаю прежние параметры RemnaNode.'
    if [[ -s $WORK_DIR/previous.main-nginx ]] && restore_file "$WORK_DIR/previous.main-nginx" /etc/nginx/nginx.conf 644; then
        restored_nginx=1
    fi
    if [[ -s $WORK_DIR/previous.http ]] && restore_file "$WORK_DIR/previous.http" /etc/nginx/conf.d/remna-node.conf 644; then
        restored_nginx=1
    fi
    if ((restored_nginx)); then
        if ! nginx -t || ! systemctl reload nginx; then
            warn 'Не удалось перечитать восстановленный nginx. Проверьте nginx -t.'
        fi
    fi
    if [[ -s $WORK_DIR/previous.profile ]]; then
        restore_file "$WORK_DIR/previous.profile" "$STATE_DIR/xray-profile.json" 600
    fi
    if [[ -s $WORK_DIR/previous.outbounds ]]; then
        restore_file "$WORK_DIR/previous.outbounds" "$NODE_DIR/xray-local/$LOCAL_OUTBOUNDS" 600
    elif [[ -e $WORK_DIR/added.outbounds ]]; then
        if ! rm -f -- "$NODE_DIR/xray-local/$LOCAL_OUTBOUNDS"; then
            warn 'Не удалось удалить добавленный файл локальных выходов. Проверьте xray-local вручную.'
        fi
    fi
    if [[ -s $WORK_DIR/previous.env ]]; then
        restore_file "$WORK_DIR/previous.env" "$NODE_DIR/.env" 600
    fi
    if [[ -s $WORK_DIR/previous.yaml ]]; then
        restore_file "$WORK_DIR/previous.yaml" "$NODE_DIR/compose.yaml" 600
    fi
    if [[ -s $WORK_DIR/previous.yaml || -s $WORK_DIR/previous.env ]]; then
        if [[ -f $WORK_DIR/bridge-moved ]] && ! rebuild_node_bridge "$old_mgmt" "$NAME" "${prior[NAME]:-$NAME}"; then
            warn 'Не удалось восстановить прежнюю сеть Docker. Проверьте сеть ноды и compose.yaml.'
            exit "$rc"
        fi
        if ! compose up -d --no-deps --wait --wait-timeout 30 remnanode || ! wait_listener "${prior[NODE_PORT]:-$NODE_PORT}" 30; then
            warn 'Прежний API не ответил. Проверьте docker logs remnanode; перезагрузка запрещена.'
        fi
    fi
    exit "$rc"
}

check_compose_owner() {
    local owner
    if owner=$(docker container inspect --format '{{with .Config.Labels}}{{index . "com.docker.compose.project"}}:{{index . "com.docker.compose.service"}}{{end}}' remnanode 2>/dev/null); then
        [[ -s $NODE_DIR/compose.yaml && $owner == remna-node:remnanode ]] || die 'контейнер remnanode принадлежит другой установке'
    fi
    if owner=$(docker network inspect --format '{{with .Labels}}{{index . "com.docker.compose.project"}}:{{index . "com.docker.compose.network"}}{{end}}' "${NAME}_exit" 2>/dev/null); then
        [[ -s $NODE_DIR/compose.yaml && $owner == remna-node:egress ]] || die 'сеть Docker принадлежит другой установке'
    fi
}

deploy_node() (
    local file=$NODE_DIR/compose.yaml candidate=$WORK_DIR/compose.yaml envfile=$NODE_DIR/.env
    if [[ -s $WORK_DIR/new.env ]]; then envfile=$WORK_DIR/new.env; fi
    check_compose_owner
    docker compose --project-name remna-node --project-directory "$NODE_DIR" --env-file "$envfile" -f "$candidate" config --quiet
    [[ ! -L $NODE_DIR/xray-local ]] || die 'каталог выходов не должен быть символической ссылкой'
    if [[ $ONLY != update && $ONLY != rollback && $ONLY != replace-ip ]]; then
        install -d -m 700 "$NODE_DIR/xray-local"
        prepare_node_logs
    fi
    if [[ $INBOUND_PORTS == host ]]; then
        render_api_bind > "$WORK_DIR/bind-api.cjs"
        protect_config "$NODE_DIR/xray-local/bind-api.cjs" "$WORK_DIR/bind-api.cjs"
        if [[ ! -e $NODE_DIR/xray-local/bind-api.cjs ]]; then
            install -m 600 "$WORK_DIR/bind-api.cjs" "$NODE_DIR/xray-local/bind-api.cjs"
        fi
    fi
    if [[ -s $file ]] && ! cmp -s "$file" "$candidate"; then
        install -m 600 "$file" "$WORK_DIR/previous.yaml"
        install -m 600 "$file" "$STATE_DIR/compose.previous.yaml"
    fi
    if [[ -s $NODE_DIR/.env && $envfile != "$NODE_DIR/.env" ]] && ! cmp -s "$envfile" "$NODE_DIR/.env"; then
        install -m 600 "$NODE_DIR/.env" "$WORK_DIR/previous.env"
    fi
    if [[ -s $STATE_DIR/panel-summary.md && ( -s $WORK_DIR/previous.yaml || -s $WORK_DIR/previous.env || $ONLY == profile || $ONLY == optimize ) ]]; then
        trap 'rollback_deploy "$?"' EXIT
    fi
    if [[ $envfile != "$NODE_DIR/.env" ]]; then install -m 600 "$envfile" "$NODE_DIR/.env"; fi
    if ! cmp -s "$file" "$candidate"; then install -m 600 "$candidate" "$file"; fi
    if [[ -s $WORK_DIR/bridge ]]; then
        : > "$WORK_DIR/bridge-moved"
        rebuild_node_bridge "$MGMT_IP" "${prior[NAME]:-$NAME}" "$NAME"
    fi
    compose up -d --no-deps --wait --wait-timeout 30 remnanode
    wait_listener "$NODE_PORT" 30 || die 'API RemnaNode не открыл порт. Проверьте SECRET_KEY и docker logs remnanode.'
    if [[ $INBOUND_PORTS == host ]]; then verify_host_api; fi
    check_node_logs
    check_local_mount
    if [[ $ONLY == profile ]]; then save_panel; fi
    if [[ $ONLY == optimize && $WS == 1 ]]; then
        install -m 644 "$WORK_DIR/nginx.conf" /etc/nginx/nginx.conf
        if ! systemctl reload nginx; then
            install -m 644 "$WORK_DIR/old-nginx.conf" /etc/nginx/nginx.conf
            die 'nginx не принял новые лимиты. Восстановлен прежний конфиг; повторите --only optimize.'
        fi
    fi
    if ((TUNED)) && [[ ! -e $STATE_DIR/limits.enabled ]]; then : > "$STATE_DIR/limits.enabled"; fi
    trap - EXIT
)

migrate_http() {
    local current=/etc/nginx/conf.d/remna-node.conf backup=$STATE_DIR/http.previous.conf
    if cmp -s "$current" "$WORK_DIR/http.conf"; then return; fi
    install -m 600 "$current" "$backup"
    install -m 600 "$backup" "$WORK_DIR/previous.http"
    install -m 644 "$WORK_DIR/http.conf" "$current"
    if ! nginx -t || ! systemctl reload nginx; then
        die 'не удалось применить новый маршрут WS. Отменяю переход.'
    fi
}

# Resolve the official tag before touching Compose. Never deploy a floating
# reference or pick an arbitrary RepoDigests entry from a multi-tag image.
resolve_node_image() {
    local tag=${NODE_VERSION:-latest}
    curl -qfsS --proto '=https' --connect-timeout 10 --max-time 30 \
        "https://hub.docker.com/v2/namespaces/remnawave/repositories/node/tags/$tag" |
        python3 -I -c '
import json, re, sys
try:
    tag = json.load(sys.stdin)
except ValueError:
    sys.exit("Нет метаданных Docker Hub")
if not (tag.get("name") == sys.argv[1] and re.fullmatch(r"sha256:[0-9a-f]{64}", tag.get("digest", ""))
        and any(i.get("os") == "linux" and i.get("architecture") == "amd64" for i in tag.get("images", []))):
    sys.exit("Не найден digest remnawave/node для linux/amd64")
print("remnawave/node@" + tag["digest"])' "$tag"
}

verify_node_image() {
    local id
    id=$(docker image inspect --format '{{.Id}}' "$NODE_IMAGE")
    [[ -n $id && $(docker inspect -f '{{.Image}}' remnanode) == "$id" ]] ||
        die 'Образ контейнера не совпал с закреплённым digest RemnaNode.'
    ok "RemnaNode: $NODE_IMAGE"
}

wait_xray() {
    timeout 65 docker exec remnanode sh -ec '
        until [ "$(/command/s6-svstat -o up /run/service/xray)" = true ]; do sleep 1; done
    ' || die 'Xray не вернулся после пересоздания RemnaNode.'
}

# A node can be waiting for its first panel profile. If Xray was running,
# accepting API connections alone is not a successful update.
verify_updated_node() {
    local had_xray=$1
    verify_node_image
    if ((WS)); then
        [[ $(docker port remnanode "$NODE_PORT/tcp") == "$MGMT_IP:$NODE_PORT" &&
           $(docker port remnanode "$WS_PORT/tcp") == "127.0.0.1:$WS_PORT" &&
           $(docker port remnanode "$TCP_PORT/tcp") == "127.0.0.1:$TCP_PORT" ]] || die 'Изменились привязки портов.'
    else
        verify_publications
    fi
    verify_profile "$STATE_DIR/xray-profile.json"
    if ((had_xray)); then wait_xray; fi
    local live
    live=$(docker exec remnanode /command/s6-svstat -o up /run/service/xray)
    if [[ $live != true ]]; then
        [[ $live == false ]] || die 'Не удалось проверить процесс Xray после смены образа.'
        ((had_xray == 0)) || die 'Xray остановился после обновления.'
        warn 'До обновления Xray не работал и пока не запущен. После назначения профиля выполните --check.'
        return
    fi
    if ((WS)); then
        if ! wait_listener "$WS_PORT" 10 || ! wait_listener "$TCP_PORT" 10; then die 'Xray не восстановил порты WS/TCP.'; fi
        check_ws_upgrade
    elif [[ $INBOUND_PORTS == host ]]; then
        check_host_inbounds
    else
        check_inbound_listeners
    fi
    reconcile_outbounds check
}

update_node_image() (
    local old=$NODE_IMAGE target confirm='' had_xray=0 state
    check_managed_compose
    verify_node_image
    if [[ $ONLY == rollback ]]; then
        [[ -n $PREVIOUS_IMAGE ]] || die 'Нет предыдущего образа после успешного обновления.'
        target=$PREVIOUS_IMAGE
    elif [[ $NODE_VERSION == sha256:* ]]; then
        target=remnawave/node@$NODE_VERSION
    else
        log "Проверяю remnawave/node:${NODE_VERSION:-latest} в Docker Hub"
        target=$(resolve_node_image) || die 'Не удалось определить версию. Действующая нода не изменена.'
    fi
    if [[ $old == "$target" ]]; then ok 'Этот образ уже установлен. Контейнер не перезапускался.'; return; fi
    [[ -s $NODE_DIR/xray-local/$LOCAL_OUTBOUNDS ]] || die 'Сначала подключите локальные выходы через --only profile.'
    check_local_mount
    state=$(docker exec remnanode /command/s6-svstat -o up /run/service/xray)
    case $state in
        true) had_xray=1 ;;
        false) warn 'Xray до обновления не запущен.' ;;
        *) die 'Не удалось определить состояние Xray.' ;;
    esac
    log "Целевой образ: $target"
    warn 'Смена образа RemnaNode прервёт клиентские подключения. Проверьте совместимость версии с панелью.'
    if (( ! NON_INTERACTIVE )); then
        choose confirm 'Пересоздать только RemnaNode?' нет
        if ((!confirm)); then log 'Изменения отменены.'; return; fi
    fi
    if ! docker image inspect "$target" >/dev/null 2>&1; then
        docker pull "$target" || die 'Загрузка не удалась. Текущий контейнер не изменён.'
    fi
    [[ $(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$target") == linux/amd64 ]] || die 'Требуется образ linux/amd64.'
    NODE_IMAGE=$target
    render_compose > "$WORK_DIR/compose.yaml"
    printf '%s %s\n' "$target" "$old" > "$WORK_DIR/node.images"
    # deploy_node covers Compose and the API; keep rollback armed until the
    # formerly live inbounds, local outbounds and the durable pin are verified.
    trap 'rollback_deploy "$?"' EXIT
    deploy_node
    verify_updated_node "$had_xray"
    mv -fT "$WORK_DIR/node.images" "$STATE_DIR/node.images"
    trap - EXIT
    ok "RemnaNode: образ закреплён. Предыдущий образ: $old (--only rollback)."
)

upgrade_node() {
    local current=/etc/nginx/conf.d/remna-node.conf
    PHASE=$ONLY
    prepare_compose
    if [[ $ONLY == profile ]]; then
        [[ -s $current ]] || die 'не найден конфиг nginx этой ноды'
        if [[ -n $SOCKS_GATEWAY ]]; then verify_psiphon "$SOCKS_GATEWAY"; fi
        render_http > "$WORK_DIR/http.conf"
        render_http before-shared > "$WORK_DIR/old-http.conf"
        protect_config "$current" "$WORK_DIR/http.conf" "$WORK_DIR/old-http.conf"
        nginx -t
        if ! cmp -s "$current" "$WORK_DIR/http.conf" && ((NON_INTERACTIVE == 0)); then
            local confirmed=''
            warn 'Сначала создайте общий профиль в панели через --profile. При переходе RemnaNode перезапустится.'
            warn 'WS прервётся до выбора общего профиля и обновления привязки хостов. Внешний Path сохранится.'
            choose confirmed 'Перейти на общий профиль сейчас?' нет
            if ((confirmed == 0)); then log 'Переход отменён.'; return; fi
        fi
    fi
    install_dependencies
    PHASE=$ONLY
    deploy_node
    log "Каталог /var/log/remnanode доступен в контейнере. На VPS: $NODE_DIR/logs. Порт API: $NODE_PORT."
    if [[ $ONLY == profile ]]; then
        reconcile_outbounds apply
        show_summary
    else
        printf 'Примените профиль заново в панели, затем запустите --check для проверки процесса Xray.\n'
    fi
}

save_previous_main_nginx() {
    if [[ -s $STATE_DIR/panel-summary.md && -f /etc/nginx/nginx.conf && ! -e $WORK_DIR/previous.main-nginx ]]; then
        install -m 600 /etc/nginx/nginx.conf "$WORK_DIR/previous.main-nginx"
    fi
}

install_address_service() {
    local unit
    if [[ -f $WORK_DIR/reply-policy ]]; then
        protect_config "$STATE_DIR/reply-policy" "$WORK_DIR/reply-policy"
        install -m 700 "$WORK_DIR/reply-policy" "$STATE_DIR/reply-policy"
    fi
    install -m 644 "$WORK_DIR/remna-address.service" /etc/systemd/system/remna-address.service
    local -a units=(docker)
    if ((WS)); then units+=(nginx); fi
    for unit in "${units[@]}"; do
        install -D -m 644 "$WORK_DIR/address-dependency.conf" "/etc/systemd/system/$unit.service.d/remna-address.conf"
    done
    systemctl daemon-reload
    systemctl enable --now remna-address.service
}

install_core() {
    docker compose version >/dev/null
    mkdir -p -- "$NODE_DIR"
    chmod 700 -- "$NODE_DIR"

    PHASE=network
    if [[ $NETWORK_MODE == dual ]]; then
        log "Клиентский IP B на $CLIENT_IFACE, основной выход через IP A на $IFACE"
        install_address_service
        if [[ $CLIENT_IFACE == "$IFACE" && -z $(address_info "$CLIENT_IP") ]]; then ip address replace "$CLIENT_IP/$CLIENT_PREFIX" dev "$IFACE"; fi
        [[ $(address_info "$CLIENT_IP") == "$CLIENT_IFACE $CLIENT_PREFIX" ]] || die 'не удалось подтвердить IP B и его префикс'
    else
        log "Режим single: используется один IPv4 $MGMT_IP, IP B не добавляется"
    fi
    systemctl enable --now docker
    if ((WS)); then install_nginx; fi
    PHASE=remnanode
    deploy_node
}

install_nginx() {
    local previous=0
    if [[ -s $STATE_DIR/panel-summary.md || -f $STATE_DIR/nginx.cutover ]]; then previous=1; fi
    PHASE='nginx-http'
    install -d -m 755 /etc/nginx/stream-conf.d "/var/www/$NAME/.well-known/acme-challenge"
    if [[ ! -f $STATE_DIR/original-nginx.conf ]]; then
        install -m 600 /etc/nginx/nginx.conf "$STATE_DIR/original-nginx.conf"
    fi
    install -m 644 "$WORK_DIR/http.conf" /etc/nginx/conf.d/remna-node.conf
    install -m 644 "$WORK_DIR/stream.conf" /etc/nginx/stream-conf.d/remna-node.conf
    install -m 644 "$WORK_DIR/index.html" "/var/www/$NAME/index.html"
    local first_config=$WORK_DIR/nginx-http.conf
    if [[ -s /etc/letsencrypt/live/$WS_DOMAIN/fullchain.pem ]]; then first_config=$WORK_DIR/nginx.conf; fi
    nginx -t -c "$first_config"
    save_previous_main_nginx
    install -m 644 "$first_config" /etc/nginx/nginx.conf
    systemctl enable nginx
    # Only the initial cutover from Debian's wildcard :80 requires a full restart.
    # Do not treat a saved backup as proof that the restart succeeded.
    if ((previous)); then systemctl reload-or-restart nginx; else systemctl restart nginx; fi
    : > "$STATE_DIR/nginx.cutover"

    PHASE=certificate
    log 'Выпуск / проверка сертификата обоих доменов через HTTP-01'
    if ((EDIT_INSTALL)) && [[ $WS_DOMAIN == "${prior[WS_DOMAIN]}" && $TCP_DOMAIN == "${prior[TCP_DOMAIN]}" &&
          $NAME == "${prior[NAME]}" && $EMAIL == "${prior[EMAIL]}" ]] &&
       openssl x509 -in "/etc/letsencrypt/live/$WS_DOMAIN/fullchain.pem" -checkend 86400 -noout >/dev/null 2>&1; then
        log 'Использую действующий сертификат. Обновлением управляет certbot.timer.'
    else
        certbot certonly --webroot -w "/var/www/$NAME" --cert-name "$WS_DOMAIN" \
            --key-type ecdsa --agree-tos --non-interactive --keep-until-expiring \
            --email "$EMAIL" -d "$WS_DOMAIN" -d "$TCP_DOMAIN"
    fi
    install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy
    install -m 750 "$WORK_DIR/renew-nginx" /etc/letsencrypt/renewal-hooks/deploy/remna-nginx
    if [[ $first_config != "$WORK_DIR/nginx.conf" ]]; then
        nginx -t -c "$WORK_DIR/nginx.conf"
        save_previous_main_nginx
        install -m 644 "$WORK_DIR/nginx.conf" /etc/nginx/nginx.conf
        systemctl reload nginx
    fi
    systemctl enable --now certbot.timer
}

# An independent optimization run must not replace hand-edited nginx/Compose files.
enable_limits() {
    prepare_limits
    if ((WS)); then nginx -t -c "$WORK_DIR/nginx.conf"; fi
    deploy_node
}

# Keep host knobs separate from Docker's network namespace. Only keys that
# worked on this kernel are persisted; never reapply unrelated sysctl files.
managed_dropin() {
    local src=$1 dest=$2 mode=${3:-644}
    if [[ -L $dest ]] || { [[ -e $dest ]] && ! grep -Fxq '# Managed by remna-install' "$dest"; }; then
        die "путь занят чужой конфигурацией: $dest"
    fi
    install -D -m "$mode" "$src" "$dest"
}

socket_limit() {
    local mb=$1
    if ((mb <= 1024)); then echo 4194304
    elif ((mb <= 2048)); then echo 8388608
    elif ((mb <= 4096)); then echo 16777216
    elif ((mb <= 8192)); then echo 33554432
    else echo 67108864
    fi
}

reserved_ports() {
    local current=$1 low=$2 high=$3 port range start end
    local -a existing ports
    IFS=, read -ra existing <<< "$current"
    IFS=, read -ra ports <<< "$(container_ports)"
    if ((WS)); then ports+=("$HTTP_PORT"); fi
    for port in "${ports[@]}" 1080; do
        if ((port < low || port > high)); then continue; fi
        for range in "${existing[@]}"; do
            start=${range%-*}; end=${range#*-}
            if ((port >= start && port <= end)); then continue 2; fi
        done
        current+="${current:+,}$port"
        existing+=("$port")
    done
    printf '%s\n' "$current"
}

# Kernel triplets are tab-separated on read; use spaces in the drop-in.
tune_key() {
    local key=$1 requested=$2 previous actual pid=$3
    if ! previous=$(sysctl -n "$key" 2>/dev/null); then warn "ядро не поддерживает $key"; return; fi
    if [[ ! -f $STATE_DIR/sysctl.before ]] || ! grep -Fq "$key = " "$STATE_DIR/sysctl.before"; then
        printf '%s = %s\n' "$key" "${previous//$'\t'/ }" >> "$STATE_DIR/sysctl.before"
    fi
    if [[ $requested != "${previous//$'\t'/ }" ]]; then
        sysctl -q -w "$key=$requested" || die "не удалось применить $key"
    fi
    actual=$(sysctl -n "$key")
    actual=${actual//$'\t'/ }
    if [[ $key == net.ipv4.ip_local_reserved_ports ]]; then
        # Linux sorts and merges consecutive ranges as it writes the bitmap.
        [[ -n $actual ]] || die 'не удалось зарезервировать порты'
    else
        [[ $actual == "$requested" ]] || die "проверка $key: $actual вместо $requested"
    fi
    printf '%s = %s\n' "$key" "$actual" >> "$WORK_DIR/sysctl.conf"
    case $key in
        # default_qdisc is registered only in init_net; never write it via nsenter.
        net.ipv4.tcp_*|net.ipv4.udp_*)
            previous=$(nsenter -t "$pid" -n sysctl -n "$key")
            if [[ ${previous//$'\t'/ } != "$actual" ]]; then
                nsenter -t "$pid" -n sysctl -q -w "$key=$actual"
                previous=$(nsenter -t "$pid" -n sysctl -n "$key")
                [[ ${previous//$'\t'/ } == "$actual" ]] || die "RemnaNode: не применён $key"
            fi ;;
    esac
}

tune_network() {
    local mb=$1 pid limit conntrack current lo hi ports merged module key old min initial ceiling
    pid=$(node_pid)
    limit=$(socket_limit "$mb")
    conntrack=$((mb * 64))
    if ((conntrack < 65536)); then conntrack=65536; fi
    if ((conntrack > 1048576)); then conntrack=1048576; fi
    printf '# Managed by remna-install\n' > "$WORK_DIR/sysctl.conf"
    printf '# Managed by remna-install\n' > "$WORK_DIR/modules.conf"
    for module in tcp_bbr sch_fq nf_conntrack; do
        if modprobe "$module" 2>/dev/null; then printf '%s\n' "$module" >> "$WORK_DIR/modules.conf"; fi
    done
    if [[ " $(sysctl -n net.ipv4.tcp_available_congestion_control) " == *' bbr '* ]]; then
        tune_key net.ipv4.tcp_congestion_control bbr "$pid"
    else warn 'BBR недоступен, сохраняю штатный TCP-алгоритм'; fi
    if grep -Fqx sch_fq "$WORK_DIR/modules.conf"; then
        tune_key net.core.default_qdisc fq "$pid"
    else warn 'fq недоступен, очередь не изменена'; fi
    for key in rmem wmem; do
        # Raise ceilings, not the memory reserved by each new connection.
        old=$(sysctl -n "net.core.${key}_max")
        tune_key "net.core.${key}_max" "$((old > limit ? old : limit))" "$pid"
        read -r min initial ceiling < "/proc/sys/net/ipv4/tcp_$key"
        tune_key "net.ipv4.tcp_$key" "$min $initial $((ceiling > limit ? ceiling : limit))" "$pid"
        tune_key "net.ipv4.udp_${key}_min" 16384 "$pid"
    done
    if current=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null); then
        tune_key net.netfilter.nf_conntrack_max "$((current > conntrack ? current : conntrack))" "$pid"
    else warn 'conntrack недоступен'; fi
    read -r lo hi < /proc/sys/net/ipv4/ip_local_port_range
    ports=$(sysctl -n net.ipv4.ip_local_reserved_ports)
    merged=$(reserved_ports "$ports" "$lo" "$hi")
    if [[ $merged != "$ports" || -f $STATE_DIR/ports.reserved ]]; then
        tune_key net.ipv4.ip_local_reserved_ports "$merged" "$pid"
        ports=$(sysctl -n net.ipv4.ip_local_reserved_ports)
        [[ $(reserved_ports "$ports" "$lo" "$hi") == "$ports" ]] || die 'не все порты зарезервированы'
        : > "$STATE_DIR/ports.reserved"
    fi
    managed_dropin "$WORK_DIR/modules.conf" /etc/modules-load.d/99-remna-install.conf
    managed_dropin "$WORK_DIR/sysctl.conf" /etc/sysctl.d/99-remna-install.conf
    ok "Проверены настройки сети хоста и RemnaNode. ОЗУ: $mb МиБ; TCP: $(sysctl -n net.ipv4.tcp_congestion_control)"
}

# Recalculate the mask at every boot, including after a VPS CPU resize.
render_rps_helper() {
    cat <<'RPS'
#!/bin/bash
# Managed by remna-install
set -euo pipefail
queues=(/sys/class/net/"$1"/queues/rx-*)
[[ -d ${queues[0]} ]] || exit 1
cpus=$(nproc)
if ((cpus <= ${#queues[@]})); then exit 0; fi
mask=$(awk '/^Cpus_allowed:/ {print $2}' /proc/self/status)
[[ -n $mask ]] || exit 1
flows=4096
while ((flows * ${#queues[@]} > 32768 && flows > 1)); do flows=$((flows / 2)); done
total=$(sysctl -n net.core.rps_sock_flow_entries)
if ((total < flows * ${#queues[@]})); then sysctl -q -w "net.core.rps_sock_flow_entries=$((flows * ${#queues[@]}))"; fi
for q in "${queues[@]}"; do
    echo "$mask" > "$q/rps_cpus"
    echo "$flows" > "$q/rps_flow_cnt"
    [[ $(<"$q/rps_flow_cnt") == "$flows" && $(<"$q/rps_cpus") =~ [1-9a-fA-F] ]] || exit 1
done
RPS
}

tune_receive_queues() {
    local q unit=remna-rps.service script=/usr/local/libexec/remna-rps
    local -a queues=(/sys/class/net/"$IFACE"/queues/rx-*)
    if [[ ! -d ${queues[0]} ]] || (($(nproc) <= ${#queues[@]})); then
        log 'RPS не требуется: нет дефицита очередей RX'; return
    fi
    for q in "${queues[@]}"; do
        if [[ ! -w $q/rps_cpus || ! -w $q/rps_flow_cnt ]]; then warn 'RPS/RFS недоступны на этом интерфейсе'; return; fi
    done
    if [[ ! -f $STATE_DIR/rps.before ]]; then
        {
            sysctl net.core.rps_sock_flow_entries
            for q in "${queues[@]}"; do printf '%s %s %s\n' "$q" "$(<"$q/rps_cpus")" "$(<"$q/rps_flow_cnt")"; done
        } > "$STATE_DIR/rps.before"
    fi
    render_rps_helper > "$WORK_DIR/rps"
    cat > "$WORK_DIR/$unit" <<EOF
# Managed by remna-install
[Unit]
Description=Receive packet steering on $IFACE
Wants=network-online.target
After=network-online.target systemd-sysctl.service
[Service]
Type=oneshot
ExecStart=$script $IFACE
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
    managed_dropin "$WORK_DIR/rps" "$script" 755
    managed_dropin "$WORK_DIR/$unit" "/etc/systemd/system/$unit"
    systemctl daemon-reload
    systemctl enable "$unit"
    systemctl restart "$unit"
    log "RPS/RFS: $IFACE, очередей RX: ${#queues[@]}"
}

tune_logs() {
    local runtime_max=$(($1 / 32))
    if ((runtime_max < 16)); then runtime_max=16; fi
    if ((runtime_max > 64)); then runtime_max=64; fi
    cat > "$WORK_DIR/journal.conf" <<EOF
# Managed by remna-install
[Journal]
SystemMaxUse=256M
SystemMaxFileSize=32M
RuntimeMaxUse=${runtime_max}M
MaxRetentionSec=7day
EOF
    local target=/etc/systemd/journald.conf.d/60-remna-install.conf
    if ! cmp -s "$WORK_DIR/journal.conf" "$target"; then
        managed_dropin "$WORK_DIR/journal.conf" "$target"
        systemctl restart systemd-journald.service
    fi
    # Use Debian's nginx policy and Docker's capped local driver. No competing glob.
    logrotate -d /etc/logrotate.conf > "$WORK_DIR/rotation.log" 2>&1 || die 'ошибка logrotate, проверьте logrotate -d /etc/logrotate.conf'
    if ((WS)); then
        grep -Fq '/var/log/nginx/error.log' "$WORK_DIR/rotation.log" || die 'нет ротации error.log, проверьте /etc/logrotate.d/nginx'
    fi
    ok 'Ротация журналов проверена, journald ограничен. Журналы Docker: 3 × 10 МиБ.'
}

tune_zram() {
    local swap
    if (($1 > 2048)); then warn 'ZRAM пропущен: ОЗУ больше 2 ГиБ'; return; fi
    swap=$(swapon --noheadings --show=NAME)
    if [[ -n $swap ]]; then log 'Уже активен swap, не изменяю'; return; fi
    if awk '!/^[[:space:]]*#/ && $3=="swap" {found=1} END{exit !found}' /etc/fstab; then
        log 'В /etc/fstab уже настроен swap, пропускаю ZRAM'; return
    fi
    if [[ ! -f /etc/systemd/zram-generator.conf.d/60-remna-install.conf ]] &&
        { [[ -e /sys/block/zram0 || -e /etc/systemd/zram-generator.conf ]] || compgen -G '/etc/systemd/zram-generator.conf.d/*.conf' >/dev/null; }; then
        warn 'ZRAM уже настроен администратором, пропускаю'; return
    fi
    cat > "$WORK_DIR/zram.conf" <<'ZRAM'
# Managed by remna-install
[zram0]
host-memory-limit = 2048
zram-fraction = 0.5
max-zram-size = 1024
ZRAM
    managed_dropin "$WORK_DIR/zram.conf" /etc/systemd/zram-generator.conf.d/60-remna-install.conf
    apt_install systemd-zram-generator
    systemctl daemon-reload
    systemctl start dev-zram0.swap
    swap=$(swapon --noheadings --show=NAME)
    swap=${swap//$'\n'/ }
    [[ " $swap " == *' /dev/zram0 '* ]] || die 'не подтверждена активация ZRAM'
    ok 'ZRAM активен'
}

optimize_node() {
    local mb
    mb=$(awk '/^MemTotal:/ {print int(($2+1023)/1024)}' /proc/meminfo)
    [[ $mb =~ ^[1-9][0-9]*$ ]] || die 'не удалось определить размер ОЗУ'
    tune_network "$mb"
    tune_receive_queues
    tune_logs "$mb"
    if ((ZRAM)); then tune_zram "$mb"; fi
}

# Keep only the CPU level supported by every online vCPU. Linux reports LZCNT
# as abm and exposes AVX only when the OS can save and restore its state.
xanmod_isa() {
    awk '
        function has(list,    a,n,i) {
            n=split(list,a," ")
            for (i=1;i<=n;i++) if (count[a[i]] != cpus) return 0
            return 1
        }
        /^flags[[:space:]]*:/ {
            cpus++
            for (i=3;i<=NF;i++) count[$i]++
        }
        END {
            if (!cpus || !has("sse sse2")) exit 1
            if (!has("cx16 lahf_lm pni popcnt ssse3 sse4_1 sse4_2")) print "x64v1"
            else if (has("avx avx2 bmi1 bmi2 f16c fma movbe xsave") && (has("abm") || has("lzcnt"))) print "x64v3"
            else print "x64v2"
        }
    ' /proc/cpuinfo
}

check_dpkg() {
    local audit
    audit=$(dpkg --audit)
    [[ -z $audit ]] || die 'есть незавершённые операции dpkg. Проверьте dpkg --audit; не перезагружайте VPS.'
}

require_unsigned_boot() {
    if [[ -d /sys/firmware/efi ]]; then
        local state
        state=$(LC_ALL=C mokutil --sb-state) || die 'не удалось определить статус Secure Boot'
        [[ $state == 'SecureBoot disabled'* ]] || die 'Secure Boot включён или статус неизвестен. XanMod не разрешён.'
    fi
}

# Return the member paths of an initrd. Debian and older Ubuntu use
# initramfs-tools (lsinitramfs); newer Ubuntu images can use dracut/3cpio.
initrd_listing() {
    local image=$1 listing
    if command -v 3cpio >/dev/null 2>&1 && listing=$(3cpio --list "$image" 2>/dev/null); then
        printf '%s\n' "$listing"
    elif command -v lsinitramfs >/dev/null 2>&1 && listing=$(lsinitramfs "$image" 2>/dev/null); then
        printf '%s\n' "$listing"
    elif command -v lsinitrd >/dev/null 2>&1 && listing=$(lsinitrd "$image" 2>/dev/null | awk '{print $NF}'); then
        printf '%s\n' "$listing"
    else
        return 1
    fi
}

# GRUB may change its first entry during the kernel post-install hook. Require an
# actual linux + initrd pair, not a match in a comment or in the recovery title.
verify_kernel() {
    local kernel=$1 driver module cfg=/boot/grub/grub.cfg initrd=/boot/initrd.img-$1
    if ! command -v modinfo >/dev/null || ! command -v grub-script-check >/dev/null ||
        { ! command -v lsinitramfs >/dev/null && ! command -v 3cpio >/dev/null && ! command -v lsinitrd >/dev/null; }; then
        die 'для проверки загрузки нужны средство просмотра initrd (lsinitramfs, 3cpio или lsinitrd), kmod и grub-common. Автоматический reboot отключён.'
    fi
    [[ $kernel =~ ^[[:alnum:].+_~-]+$ && -s /boot/vmlinuz-$kernel && -s $initrd && -d /lib/modules/$kernel ]] ||
        die "нет образа, initramfs или модулей $kernel. Не перезагружайте VPS."
    initrd_listing "$initrd" | grep -Ex '(\./)?init' >/dev/null || die "повреждён initramfs $kernel. Не перезагружайте VPS."
    local nic
    local -a nics=("$IFACE")
    if [[ $CLIENT_IFACE != "$IFACE" ]]; then nics+=("$CLIENT_IFACE"); fi
    for nic in "${nics[@]}"; do
        driver=/sys/class/net/$nic/device/driver
        if [[ -e $driver/module ]]; then driver=$driver/module; fi
        [[ -e $driver ]] || die "не определён драйвер сети $nic"
        driver=$(readlink -f "$driver")
        driver=${driver##*/}
        module=$(modinfo -k "$kernel" -F filename "$driver") || die "нет драйвера $driver для $kernel. Не перезагружайте VPS."
        [[ $module == '(builtin)' || -s $module ]] || die "нет модуля $driver для $kernel"
    done
    [[ -s $cfg ]] || die 'нет /boot/grub/grub.cfg, проверьте загрузчик вручную'
    grub-script-check "$cfg" || die 'не удалось проверить /boot/grub/grub.cfg'
    awk -v v="$kernel" '
        function matches(path,name) { sub(/^.*\//,"",path); return path==name v }
        $1=="menuentry" { image=0; entry=($0 !~ /--class recovery|gnulinux-.*-recovery-/) }
        $1=="}" { image=0 }
        entry && ($1=="linux" || $1=="linuxefi") { image=matches($2,"vmlinuz-") }
        image && ($1=="initrd" || $1=="initrdefi") {
            for (i=2;i<=NF;i++) if (matches($i,"initrd.img-")) ok=1
        }
        END { exit !ok }
    ' "$cfg" || die "GRUB не содержит пары ядро/initramfs для $kernel. Не перезагружайте VPS."
    ok "Проверены $kernel, initramfs, драйверы сети (${nics[*]}) и запись GRUB"
}

root_controller_drivers() {
    local dir=$1 driver
    while [[ $dir == /sys/devices/* ]]; do
        if [[ -L $dir/driver ]]; then
            driver=$(readlink -f "$dir/driver" 2>/dev/null || true)
            driver=${driver##*/}
            case $driver in
                ''|sd|sd_mod|scsi_mod|libata|pcieport|pci|pci_express) ;;
                *) printf '%s\n' "$driver" ;;
            esac
        fi
        dir=${dir%/*}
    done
}

# The stock cloud kernel can have the root device or filesystem built in while
# XanMod ships it as a module. Modules on the unmounted root do not help boot.
verify_root_drivers() {
    local kernel=$1 dev driver fs file listing
    local -a required=() controllers=()
    dev=$(readlink -f "/sys/dev/block/$(findmnt -rn -o MAJ:MIN --target /)")
    if [[ -f $dev/partition ]]; then dev=${dev%/*}; fi
    case ${dev##*/} in
        vd[a-z]*) required+=(virtio_pci virtio_blk) ;;
        xvd[a-z]*) required+=(xen_blkfront) ;;
        nvme*n*) required+=(nvme) ;;
        sd[a-z]*)
            required+=(sd_mod)
            if [[ $dev == */virtio*/host* ]]; then
                required+=(virtio_pci virtio_scsi)
            else
                mapfile -t controllers < <(root_controller_drivers "$dev" | sort -u)
                ((${#controllers[@]} > 0)) ||
                    die 'Не удалось определить драйвер контроллера системного диска. Проверьте initramfs вручную до перезагрузки.'
                required+=("${controllers[@]}")
            fi ;;
        *) die 'Не удалось проверить драйвер системного диска. Проверьте initramfs вручную до перезагрузки.' ;;
    esac
    fs=$(findmnt -rn -o FSTYPE --target /)
    required+=("$fs")
    listing=$(initrd_listing "/boot/initrd.img-$kernel" | sed 's#^\./##; s#^/##') ||
        die "не удалось прочитать initramfs $kernel. Не перезагружайте VPS."
    for driver in "${required[@]}"; do
        file=$(modinfo -k "$kernel" -F filename "$driver") || die "Нет драйвера $driver для загрузки $kernel"
        if [[ $file != '(builtin)' ]] && ! grep -Fxq "${file#/}" <<< "$listing" && ! grep -Fxq "usr/${file#/}" <<< "$listing"; then
            die "Модуль $driver отсутствует в initramfs $kernel. Не перезагружайте VPS."
        fi
    done
    ok "Проверены драйверы системного диска и $fs для $kernel"
}

verify_boot() {
    local kernel running
    check_dpkg
    running=$(uname -r)
    if [[ $XANMOD != 1 && ! -e $STATE_DIR/xanmod.pending && ! -s $STATE_DIR/xanmod.kernel ]]; then
        return
    fi
    if [[ -e $STATE_DIR/xanmod.pending ]]; then
        [[ $XANMOD == 1 ]] || die 'установка прервана. Не перезагружайте VPS; проверьте dpkg и повторите --only xanmod.'
        kernel=$(<"$STATE_DIR/xanmod.pending")
    elif [[ -s $STATE_DIR/xanmod.kernel ]]; then
        kernel=$(<"$STATE_DIR/xanmod.kernel")
    else
        verify_kernel "$running"
        return
    fi
    [[ $kernel =~ ^[0-9][0-9.]+-x64v[123]-xanmod[0-9]+$ ]] || die 'неизвестная версия сохранённого XanMod'
    require_unsigned_boot
    if [[ $running != "$kernel" ]]; then verify_kernel "$kernel"; fi
    verify_kernel "$running"
    if [[ $XANMOD == 1 ]]; then
        verify_root_drivers "$kernel"
        mv -f "$STATE_DIR/xanmod.pending" "$STATE_DIR/xanmod.kernel"
        ok "XanMod LTS $kernel установлен. После перезагрузки проверьте выбранное ядро через --check."
    fi
}

xanmod_key() {
    local dir=$1 fingerprint=D38D7D1DA1349567ADED882D86F7D09EE734E623 got
    local -a fetch=(curl -qfsSL --proto '=https' --proto-redir '=https' --connect-timeout 8 --max-time 30 -o "$dir/key.asc")
    "${fetch[@]}" https://dl.xanmod.org/archive.key ||
        "${fetch[@]}" "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x$fingerprint"
    local -a gpg_cmd=(gpg --batch --no-options --homedir "$dir/gnupg")
    mkdir -p -- "$dir/gnupg"
    chmod 700 -- "$dir/gnupg"
    "${gpg_cmd[@]}" --dearmor --output "$dir/archive.gpg" "$dir/key.asc"
    # Reject bundles containing any additional primary key.
    got=$("${gpg_cmd[@]}" --with-colons --show-keys "$dir/archive.gpg" |
        awk -F: '$1=="pub" {primary=1} $1=="fpr" && primary {print $10; primary=0}')
    [[ $got == "$fingerprint" ]] || die 'ключ XanMod не соответствует закреплённому отпечатку'
    printf 'deb [arch=amd64 signed-by=%s/archive.gpg,%s] https://deb.xanmod.org %s main\n' "$dir" "$fingerprint" "$OS_CODENAME" > "$dir/xanmod.list"
    chmod 644 "$dir/archive.gpg" "$dir/xanmod.list"
}

xanmod_image() {
    local name
    name=$(awk '/^Depends:/ {for(i=2;i<=NF;i++) if($i ~ /^linux-image-/) {sub(/,$/,"",$i); print $i}}')
    [[ $name =~ ^linux-image-[0-9][0-9.]+-${1}-xanmod[0-9]+$ ]] || die 'неожиданный пакет ядра в индексе XanMod'
    printf '%s\n' "$name"
}

xanmod_cleanup() {
    local rc=$1 dir=$2
    rm -rf -- "$dir"
    if ! apt-get --error-on=any update -qq; then
        warn 'Проверка обычных источников APT не прошла. Перезагрузка запрещена.'
        if ((rc == 0)); then rc=1; fi
    fi
    if ((rc != 0)); then
        if [[ -e $STATE_DIR/xanmod.pending ]]; then
            warn 'Ядро могло измениться. Не перезагружайте VPS до проверки /boot и повторного --only xanmod.'
        else
            warn 'Перезагрузка отменена; проверьте источники APT и повторите --only xanmod.'
        fi
    fi
    exit "$rc"
}

install_xanmod() (
    local dir virt isa meta image kernel version path free running pkg
    unset APT_CONFIG
    local -a prerequisites=(gpg kmod)
    export LC_ALL=C
    umask 022
    check_dpkg
    virt=$(systemd-detect-virt) || die 'XanMod: не удалось подтвердить тип виртуализации VPS'
    case $virt in
        kvm|qemu) ;;
        xen) grep -Eixq 'hvm|pvh' /sys/hypervisor/guest_type || die 'XanMod: нужен Xen HVM/PVH' ;;
        *) die 'XanMod: требуется KVM/QEMU или Xen HVM/PVH, не общее ядро хоста' ;;
    esac
    for pkg in update-grub grub-script-check update-initramfs; do
        command -v "$pkg" >/dev/null || die "нет $pkg, требуется установленный GRUB и initramfs-tools/dracut"
    done
    if ! command -v lsinitramfs >/dev/null && ! command -v 3cpio >/dev/null && ! command -v lsinitrd >/dev/null; then
        die 'нет средства просмотра initrd (lsinitramfs, 3cpio или lsinitrd)'
    fi
    [[ $OS_CODENAME =~ ^[a-z][a-z0-9-]*$ ]] || die 'не удалось определить кодовое имя ОС для XanMod'
    curl -qfsSL --proto '=https' --connect-timeout 8 --max-time 20 -o /dev/null \
        "https://deb.xanmod.org/dists/$OS_CODENAME/Release" ||
        die "XanMod не публикует ядра для $OS_NAME ($OS_CODENAME); пропустите --xanmod"
    if [[ -d /sys/firmware/efi ]]; then prerequisites+=(mokutil); fi
    apt-get --error-on=any update -qq
    apt_install "${prerequisites[@]}"
    require_unsigned_boot
    running=$(uname -r)
    verify_kernel "$running"
    verify_root_drivers "$running"
    isa=$(xanmod_isa) || die 'не удалось определить поддерживаемую сборку x86-64'
    for path in /boot /var/cache/apt /lib/modules /; do
        free=$(df -Pm "$path" | awk 'NR==2 {print $4}')
        [[ $free =~ ^[0-9]+$ ]] || die "не удалось проверить место в $path"
        if [[ $path == /boot ]]; then
            ((free >= 256)) || die 'нужно не менее 256 МиБ в /boot'
        else
            ((free >= 1536)) || die "нужно не менее 1536 МиБ в $path"
        fi
    done
    meta=linux-xanmod-lts-$isa
    log "XanMod LTS: $meta. Текущее ядро $running останется в GRUB."
    # Never enable the source in /etc/apt. Only this process sees the signing
    # key, package lists and archives. Keep _apt access away from node secrets.
    dir=$(mktemp -d /var/cache/apt/remna-xanmod.XXXXXXXX)
    trap 'xanmod_cleanup "$?" "$dir"' EXIT
    chmod 755 "$dir"
    id -u _apt >/dev/null 2>&1 || die 'не найден пользователь _apt'
    mkdir -p "$dir/lists/partial" "$dir/archives/partial"
    chmod 700 "$dir/lists/partial" "$dir/archives/partial"
    chown _apt:root "$dir/lists/partial" "$dir/archives/partial"
    xanmod_key "$dir"
    local -a opts=(
        -o "Dir::Etc::sourcelist=$dir/xanmod.list" -o 'Dir::Etc::sourceparts=-'
        -o "Dir::State::lists=$dir/lists" -o "Dir::Cache::archives=$dir/archives"
        -o "Dir::Cache::pkgcache=$dir/pkgcache.bin" -o "Dir::Cache::srcpkgcache=$dir/srcpkgcache.bin"
        -o DPkg::Lock::Timeout=120 -o Acquire::Languages=none
    )
    apt-get "${opts[@]}" --error-on=any update -qq
    version=$(apt-cache "${opts[@]}" policy "$meta" | awk '$1=="Candidate:" {print $2}')
    [[ $version =~ ^[0-9][a-zA-Z0-9+:~.-]*$ ]] || die "в репозитории XanMod для $OS_CODENAME нет LTS для этого CPU"
    image=$(apt-cache "${opts[@]}" show "$meta=$version" | xanmod_image "$isa")
    kernel=${image#linux-image-}
    local -a install_args=("${opts[@]}" -y --no-remove --no-install-recommends)
    apt-get "${install_args[@]}" --download-only install "$meta=$version"
    printf '%s\n' "$kernel" > "$STATE_DIR/xanmod.pending"
    apt-get "${install_args[@]}" --no-download install "$meta=$version"
    check_dpkg
    for pkg in "$meta" "$image"; do
        [[ $(dpkg-query -W -f='${db:Status-Abbrev}' "$pkg") == ii* ]] || die "не подтверждена установка $pkg"
    done
)

run_optimization() {
    if ((TUNED == 0)); then enable_limits; fi
    optimize_node
}

# Don't invoke a whole function in an if/|| condition: Bash disables errexit in
# that entire call tree. Each optional step must stop at its first real error.
optional_step() {
    local name=$1 rc
    shift
    PHASE=$name
    log "$name"
    set +e
    (set -e; trap - ERR; "$@")
    rc=$?
    set -e
    if ((rc != 0)); then
        if ((rc >= 128)); then exit "$rc"; fi
        FAILED+=("$name")
        warn "Этап $name не пройден (код $rc). Повторите с --only $name."
    fi
}

run_components() {
    if ((WARP)); then optional_step warp install_warp; fi
    if ((PSIPHON)); then optional_step psiphon install_psiphon; fi
    if ((OPTIMIZE)); then optional_step optimize run_optimization; fi
    if [[ -n $LIMIT && $shaper_moved_for_edit == 0 ]]; then optional_step shaper configure_shaper; fi
    load_components
    PHASE=verification
    section 'Проверка ноды'
    verify_install
    if [[ -n $SOCKS_GATEWAY && $PSIPHON == 0 && $ONLY != warp ]]; then
        log 'Проверяю сохранённый Psiphon без переустановки.'
        optional_step psiphon verify_psiphon "$SOCKS_GATEWAY"
        PHASE=verification
    fi
    if [[ $MODE == install || ( ${#FAILED[@]} == 0 && ( $ONLY == warp || $ONLY == psiphon ) ) ]]; then
        PHASE=outbounds
        save_panel
        reconcile_outbounds apply
    else
        verify_profile "$STATE_DIR/xray-profile.json"
    fi
    if ((EDIT_INSTALL)); then PHASE=settings; commit_reinstall; fi
    # Even a partial install must provide the recovery commands printed below.
    if [[ $MODE == install ]]; then PHASE=cli; install_cli; fi
    if ((${#FAILED[@]})); then
        show_summary
        if [[ " ${FAILED[*]} " == *' psiphon '* ]]; then
            warn 'После устранения причины повторите только Psiphon: remnainstall --only psiphon (меню 5 → 2).'
        fi
        die "Не завершены: ${FAILED[*]}. Параметры ноды сохранены. Ядро и перезагрузка пропущены."
    fi
}

finish_install() {
    local reboot_now=''
    # Keep the full, pipeable report at its original position. In a terminal
    # include any just-installed kernel before offering to reboot.
    if (( ! UI_TTY )); then show_summary; fi
    if [[ -n $ONLY && $ONLY != optimize && $ONLY != xanmod ]]; then
        if ((UI_TTY)); then show_summary; fi
        return
    fi
    if ((NON_INTERACTIVE)); then XANMOD=${XANMOD:-0}; fi
    section 'Ядро и перезагрузка'
    if [[ $XANMOD != 0 ]]; then
        log "Ядро: $(uname -r). XanMod LTS обновляется отдельно через --only xanmod. Нужен доступ к консоли VPS."
        choose XANMOD 'Установить XanMod LTS из временного источника APT?' нет
    fi
    if ((XANMOD)); then
        PHASE=xanmod
        install_xanmod
    elif ((NON_INTERACTIVE)); then
        return
    fi
    PHASE=boot
    (verify_boot)
    if ((UI_TTY)); then show_summary; fi
    if ((NON_INTERACTIVE)); then
        log 'Автоматическая перезагрузка отключена. После перезагрузки запустите --check.'
        return
    fi
    choose reboot_now 'Перезагрузить VPS сейчас? SSH-соединение прервётся' нет
    if ((reboot_now)); then
        log 'После повторного подключения запустите --check.'
        systemctl reboot
    else
        log 'Перезагрузка отложена.'
    fi
}

check_xray_process() {
    local state
    state=$(docker exec remnanode /command/s6-svstat -o up,exitcode /run/service/xray)
    if [[ $state != 'true '* ]]; then
        die "Xray не запущен (s6: $state). Примените профиль в панели и проверьте последнюю ошибку ноды."
    fi
    ok 'Процесс Xray запущен'
}

# Use the host network, like a client connecting to IP B. Never send the UUID
# to an address from the supplied URL or put it in argv, files or diagnostics.
check_tcp() {
    PHASE=tcp
    check_xray_process
    local mapped
    mapped=$(docker port remnanode "$TCP_PORT/tcp")
    [[ $mapped == "127.0.0.1:$TCP_PORT" ]] || die "ожидалась публикация TCP на 127.0.0.1:$TCP_PORT"
    wait_listener "$TCP_PORT" 3 || die "нет слушателя Xray на $TCP_PORT. Выберите TCP inbound на ноде и примените профиль."
    ok "Xray слушает TCP $TCP_PORT, порт опубликован только на localhost"
    check_domain_dns TCP_DOMAIN
    ok "DNS TCP: $CLIENT_IP, без AAAA"
    python3 -I - "$CLIENT_IP" "$TCP_DOMAIN" "$TCP_PORT" "$NON_INTERACTIVE" "${UI_AMBER}Ссылка vless:// TCP из подписки${UI_RESET}" <<'PY'
import socket, ssl, struct, sys, uuid
from urllib.parse import parse_qs, urlsplit

ip, domain, backend, unattended, label = sys.argv[1:]
domain = domain.lower()
context = ssl.create_default_context()

def connect_tls():
    return context.wrap_socket(socket.create_connection((ip, 443), timeout=8), server_hostname=domain)

try:
    with connect_tls() as conn:
        print(f'TLS: {conn.version()}, сертификат и SNI подтверждены. Это ещё не проверка VLESS.', flush=True)
except OSError:
    sys.exit(f'Ошибка TLS. Проверьте сертификат TCP-домена и доступность nginx на {ip}:443.')

if unattended == '1':
    sys.exit(0)
# stdin carries this Python script. Read the link directly from the terminal.
try:
    with open('/dev/tty', encoding='utf-8') as tty, open('/dev/tty', 'w', encoding='utf-8') as screen:
        print(f'  {label} (ввод виден)\n    Ctrl+U — очистить, Enter — пропустить\n  > ',
              end='', file=screen, flush=True)
        link = tty.readline()
except OSError:
    sys.exit('Нет терминала. Для проверки без ссылки укажите --non-interactive.')
if not link:
    sys.exit('Ввод ссылки отменён.')
link = link.strip()
if not link:
    print('Проверка VLESS пропущена.')
    sys.exit(0)
try:
    url = urlsplit(link)
    user = uuid.UUID(url.username or '')
    port = url.port
    args = parse_qs(url.query, keep_blank_values=True, max_num_fields=64)
except ValueError:
    sys.exit('Некорректная TCP-ссылка или UUID.')
if url.scheme != 'vless' or url.hostname not in (domain, ip) or port != 443:
    sys.exit('Нужна VLESS-ссылка TCP-хоста этой ноды на порту 443, не WS.')
if args.get('type', ['tcp']) not in (['tcp'], ['raw']) or args.get('headerType', ['none']) not in ([''], ['none']):
    sys.exit('Нужен транспорт TCP (raw), без HTTP-заголовка.')
if args.get('security') != ['tls'] or [v.lower() for v in args.get('sni', [url.hostname])] != [domain]:
    sys.exit('Задайте TLS и SNI TCP-домена: без него nginx направит соединение на сайт, а не в TCP inbound.')
if args.get('allowInsecure', ['0']) not in (['0'], ['false']):
    sys.exit('Отключите Allow insecure. Сертификат TCP-домена должен проверяться.')
if args.get('flow', ['']) != [''] or args.get('encryption', ['none']) != ['none']:
    sys.exit('Оставьте Flow пустым, без Vision, encryption=none. TLS завершается в nginx.')
print('Базовые параметры ссылки совпадают. Проверяю передачу данных через VLESS.', flush=True)

# VLESS v0, no flow, TCP to an HTTP endpoint. Only the local Xray sees the ID.
target = b'www.cloudflare.com'
request = (b'\0' + user.bytes + b'\0\1' + struct.pack('!HBB', 80, 2, len(target)) + target +
           b'HEAD / HTTP/1.1\r\nHost: ' + target + b'\r\nConnection: close\r\n\r\n')

def probe(via_tls):
    try:
        with (connect_tls() if via_tls else socket.create_connection(('127.0.0.1', int(backend)), timeout=8)) as sock:
            sock.sendall(request)
            with sock.makefile('rb') as reply:
                prefix = reply.read(2)
                if prefix == b'HT':
                    return 'http'
                if len(prefix) != 2 or prefix[0] != 0:
                    return 'no-vless'
                reply.read(prefix[1])
                return 'ok' if reply.read(5) == b'HTTP/' else 'no-http'
    except OSError:
        return 'no-response'

result = probe(True)
if result == 'ok':
    print('VLESS TCP через клиентский IPv4:443 и nginx передал HTTP-ответ. Если клиент не работает, проверьте подписку, Mux и сеть клиента.')
elif result == 'http':
    sys.exit('Вместо VLESS ответил HTTP-сервер. Проверьте map по SNI в nginx stream.')
elif result == 'no-http':
    sys.exit('Есть заголовок VLESS, но нет HTTP-ответа. Проверьте маршрутизацию и исходящий HTTP.')
elif probe(False) == 'ok':
    sys.exit('VLESS напрямую на localhost работает, через TLS нет. Проверьте map TCP-домена в nginx stream.')
else:
    sys.exit('Нет ответа VLESS даже напрямую. Проверьте доступ пользователя к TCP inbound в скваде, UUID, маршрутизацию и исходящий HTTP.')
PY
}

# Both listeners can be up while the selected panel profile still expects the
# old WS path. Exercise the external path via TLS without sending a user's UUID.
check_ws_upgrade() {
    python3 -I - "$CLIENT_IP" "$WS_DOMAIN" 3<<< "$WS_PATH" <<'PY'
import base64, hashlib, http.client, os, socket, ssl, sys
ip, domain = sys.argv[1:]
with os.fdopen(3) as source:
    path = source.readline().strip()
key = base64.b64encode(os.urandom(16)).decode()
accept = hashlib.sha1((key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()
request = (f'GET {path} HTTP/1.1\r\nHost: {domain}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
           f'Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n')
try:
    context = ssl.create_default_context()
    with socket.create_connection((ip, 443), timeout=6) as raw, context.wrap_socket(raw, server_hostname=domain) as conn:
        conn.sendall(request.encode('ascii'))
        with http.client.HTTPResponse(conn) as response:
            response.begin()
            if response.status != 101 or response.getheader('Sec-WebSocket-Accept') != base64.b64encode(accept).decode():
                sys.exit(f'WS: HTTP {response.status}, нет WebSocket Upgrade. Сверьте Path хоста, nginx и профиль в панели.')
except (OSError, http.client.HTTPException):
    sys.exit('WS: нет корректного ответа через TLS. Проверьте nginx и активный inbound WebSocket.')
print(f'WebSocket: HTTP 101 через {ip}:443, nginx и Xray. Без проверки UUID.')
PY
}

check_inbound_listeners() {
    local binding sockets flag pid
    ((${#INBOUNDS[@]} + ${#LOCAL_INBOUNDS[@]})) || return 0
    pid=$(node_pid)
    for binding in "${INBOUNDS[@]}" "${LOCAL_INBOUNDS[@]}"; do
        flag=-ltn
        if [[ $binding == */udp ]]; then flag=-lun; fi
        sockets=$(nsenter -t "$pid" -n ss -H "$flag" "sport = :${binding%/*}")
        awk 'NF && $4 !~ /^(127\.|\[::1\]:)/ {found=1} END {exit !found}' <<< "$sockets" ||
            die "Docker публикует $binding, но нет доступного слушателя в контейнере. Проверьте inbound профиля панели."
        ok "Контейнер слушает $binding"
    done
}

system_info() {
    local kernel=$1 tcp=$2 default_qdisc=$3 active_qdiscs=$4
    if ((UI_TTY)); then
        section 'Система'
        printf '    Ядро          %s\n    TCP           %s\n' "$kernel" "$tcp"
        printf '    Очередь       %s: %s\n    По умолчанию  %s\n' "$IFACE" "$active_qdiscs" "$default_qdisc"
    else
        printf 'Ядро: %s | TCP: %s | Очередь по умолчанию: %s | %s: %s\n' "$kernel" "$tcp" "$default_qdisc" "$IFACE" "$active_qdiscs"
    fi
}

# Only inspect local kernel state. A route lookup sends no packets; neither
# address order nor a default route proves ownership of a replacement IP.
ip_snapshot() {
    python3 -I - "$IFACE" "$MGMT_IP" "$CLIENT_IFACE" "$CLIENT_IP" "$CLIENT_PREFIX" "$NETWORK_MODE" <<'PY'
import json, subprocess, sys

a, management, b, client, prefix, mode = sys.argv[1:]
links = json.loads(subprocess.check_output(['ip', '-j', 'address', 'show']))
interfaces = {link['ifname']: link for link in links}
addresses = {}
for link in links:
    for entry in link.get('addr_info', []):
        if entry['family'] == 'inet' and entry['scope'] == 'global':
            addresses.setdefault(entry['local'], []).append((link['ifname'], entry['prefixlen']))
route = subprocess.run(['ip', '-j', '-4', 'route', 'get', '1.1.1.1'], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
path = {} if route.returncode else json.loads(route.stdout)[0]
issues = []
for dev in dict.fromkeys((a, b)):
    link = interfaces.get(dev)
    if not link:
        issues.append(f'{dev}: интерфейс отсутствует')
        continue
    if 'UP' not in link['flags'] or link.get('operstate') in ('DOWN', 'LOWERLAYERDOWN', 'NOTPRESENT'):
        issues.append(f'{dev}: нет связи')
    ips = sorted(f'{ip}/{bits}' for ip, locations in addresses.items() for nic, bits in locations if nic == dev)
    print(f'{dev} · IPv4: {", ".join(ips) or "нет"}')

roles = [('A', management, a, None), ('B', client, b, int(prefix))] if mode == 'dual' else [('A/B', management, a, int(prefix))]
for role, ip, dev, bits in roles:
    expected = f'{ip}/{bits}' if bits else ip
    found = addresses.get(ip, [])
    if len(found) != 1 or found[0][0] != dev or (bits and found[0][1] != bits):
        actual = ', '.join(f'{nic} /{size}' for nic, size in found) or 'нет в ОС'
        issues.append(f'{role}: ожидался {expected} на {dev}, сейчас: {actual}')
    else:
        print(f'{role}: {expected} на {dev}')
source, device = path.get('prefsrc'), path.get('dev')
if source == management and device == a:
    print(f'src: {source} на {device}')
else:
    issues.append(f'src: {source or "нет маршрута"} на {device or "—"}, ожидается A {management} на {a}')
for problem in issues:
    print(f'[!] {problem}')
if issues:
    print('Сверьте адреса у хостера. Замена A: 4 → 6, B: 4 → 3, оба: 6 → 4 → 2. Сеть не изменена.')
    print('Если нода уже работает на новых IP: 4 → 8 или remnainstall --only sync-ip.')
    sys.exit(2)
PY
}

# Read settings afresh in each snapshot. Never hold the installer lock while
# watching: the operator must be able to repair a mismatch in another session.
monitor_snapshot() (
    load_settings "$STATE_DIR/settings.conf"
    validate_settings
    ip_snapshot
)

watch_ips() {
    local previous='' current rc
    if [[ -t 0 ]]; then log 'Проверяю локальные IPv4 каждые 15 секунд. Enter — назад.'; fi
    while :; do
        rc=0
        current=$(monitor_snapshot 2>&1) || rc=$?
        if [[ $current != "$previous" ]]; then
            printf '\n[%s]\n%s\n' "$(date '+%F %T %Z')" "$current"
            if ((rc == 0)); then ok 'Адреса и src соответствуют настройкам.'; fi
            previous=$current
        fi
        if [[ -t 0 ]]; then
            if IFS= read -r -t 15 || (($? == 1)); then return 0; fi
        else
            sleep 15
        fi
    done
}

manage_ip_monitor() {
    local service=remna-ip-monitor.service candidate=$WORK_DIR/remna-ip-monitor.service
    cat > "$candidate" <<EOF
# Managed by remna-install
[Unit]
Description=RemnaNode local IPv4 address monitor
After=network-online.target remna-address.service
Wants=network-online.target
[Service]
ExecStart=$LOCAL_CLI --only ip-monitor watch
Restart=on-failure
RestartSec=15
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
[Install]
WantedBy=multi-user.target
EOF
    [[ -z $(systemctl show -p DropInPaths --value "$service") ]] || die "Проверьте переопределения $service."
    if [[ -e $IP_MONITOR_UNIT || -L $IP_MONITOR_UNIT ]]; then
        if [[ ! -f $IP_MONITOR_UNIT || -L $IP_MONITOR_UNIT ]] || ! cmp -s "$candidate" "$IP_MONITOR_UNIT"; then
            die "Чужая или изменённая служба: $IP_MONITOR_UNIT"
        fi
    elif systemctl cat "$service" >/dev/null 2>&1; then
        die "Уже существует другая служба $service."
    fi
    if [[ $MONITOR_ACTION == off ]]; then
        if [[ -f $IP_MONITOR_UNIT ]]; then
            systemctl disable --now "$service"
            rm -- "$IP_MONITOR_UNIT"
            systemctl daemon-reload
        fi
        ok 'Фоновый монитор IPv4 выключен.'
        return
    fi
    if [[ ! -x $LOCAL_CLI || -L $LOCAL_CLI ]] || ! grep -Fxq '# Managed by remna-install: remnainstall' "$LOCAL_CLI" ||
       ! grep -Fq 'ip-monitor [status|watch|on|off]' "$LOCAL_CLI"; then
        die 'Обновите remnainstall: bash install.sh --only cli.'
    fi
    install -m 644 "$candidate" "$IP_MONITOR_UNIT"
    systemctl daemon-reload
    systemctl enable --now "$service"
    systemctl is-active --quiet "$service" || die "Проверьте journalctl -u $service"
    ok "Монитор IPv4 включён. Изменения: journalctl -u $service -f"
}

check_node() {
    PHASE=diagnostics
    local state xray_up=1
    ip_snapshot || die 'Проверьте адреса и исходящий маршрут VPS перед диагностикой ноды.'
    verify_node_image
    system_dns check
    if [[ $INBOUND_PORTS == none || $INBOUND_PORTS == host ]]; then
        state=$(docker exec remnanode /command/s6-svstat -o up,exitcode,signum /run/service/xray)
        case $state in
            'true '*) ok 'Процесс Xray запущен' ;;
            'false 0 -1'|'false -1 -1') xray_up=0; warn 'Xray ещё не запущен, входы и активные выходы не проверены.' ;;
            *) die "Xray не работает (s6: $state). Проверьте журнал RemnaNode." ;;
        esac
    else
        check_xray_process
    fi
    local has_local=0 shared_profile=0 exits=$NODE_DIR/xray-local/$LOCAL_OUTBOUNDS
    if grep -Fq 'XRAY_LOCATION_CONFDIR:' "$NODE_DIR/compose.yaml"; then has_local=1; fi
    if (( ! WS )); then
        ((has_local)) && [[ -s $exits ]] || die 'Нет подключения локальных выходов. Проверьте Compose и каталог xray-local.'
    elif [[ -s $STATE_DIR/xray-profile.json ]] && grep -Eq "\"tag\"[[:space:]]*:[[:space:]]*\"$WS_TAG\"" "$STATE_DIR/xray-profile.json"; then
        shared_profile=1
    fi
    if ((shared_profile && has_local == 0)); then
        die 'Сохранён общий профиль, но Compose не подключает локальные выходы. Восстановите его через --only profile.'
    fi
    if ((has_local)); then
        check_node_logs
        check_local_mount
        if [[ -f $exits ]]; then
            render_local_outbounds > "$WORK_DIR/expected-outbounds.json"
            cmp -s "$WORK_DIR/expected-outbounds.json" "$exits" || die 'Локальные выходы расходятся с сохранёнными настройками. Проверьте xray-local.'
            if ((xray_up)); then reconcile_outbounds check; fi
        elif ((shared_profile)); then
            die 'Нет файла локальных выходов. Восстановите его через --only profile.'
        fi
    else
        warn 'Прежняя установка: нет постоянного каталога /var/log/remnanode. Для файловых логов нужен --only logs или --only profile.'
    fi
    if ((WS)); then
        wait_listener "$WS_PORT" 3 || die "Xray не слушает WS $WS_PORT. Проверьте выбранные inbound."
        wait_listener "$TCP_PORT" 3 || die "Xray не слушает TCP $TCP_PORT. Проверьте выбранные inbound."
        ok "Xray слушает оба порта: WS $WS_PORT и TCP $TCP_PORT"
        check_dns
    else
        check_inbound_listeners
    fi
    verify_install
    if ((WS)); then check_ws_upgrade; fi
    verify_profile "$STATE_DIR/xray-profile.json"
    if [[ -n $SOCKS_GATEWAY ]]; then verify_psiphon "$SOCKS_GATEWAY"; fi
    # Do not bring up a second tunnel with the live device key: WireGuard roaming
    # could redirect traffic away from the Xray instance managed by the panel.
    if [[ -z $WARP_JSON && -s $STATE_DIR/wgcf-account.toml ]]; then
        warn 'WARP: регистрация сохранена, но выход не активирован. Повторите --only warp.'
    fi
    if [[ -s $STATE_DIR/xanmod.kernel ]]; then
        local installed
        installed=$(<"$STATE_DIR/xanmod.kernel")
        if [[ $(uname -r) != "$installed" ]]; then warn "Установлено ядро $installed, но загружено другое. Проверьте выбор в GRUB."; fi
    fi
    if [[ -e $STATE_DIR/xanmod.pending ]]; then die 'установка ядра прервана; проверьте dpkg и повторите --only xanmod'; fi
    local queues
    queues=$(tc qdisc show dev "$IFACE" | awk '$1=="qdisc" && !seen[$2]++ {print $2}' | paste -sd,)
    system_info "$(uname -r)" "$(< /proc/sys/net/ipv4/tcp_congestion_control)" "$(< /proc/sys/net/core/default_qdisc)" "${queues:-нет данных}"
    if ((WS)); then openssl x509 -in "/etc/letsencrypt/live/$WS_DOMAIN/fullchain.pem" -noout -enddate; fi
    if [[ -e $SHAPER_DIR ]]; then shaper_status; fi
    if ((UI_TTY)); then ok 'Диагностика завершена.'; fi
    printf 'Для проверки пользовательского трафика используйте клиент для назначенного профиля.\n'
}

# Only change publications generated by this installer. The same transaction
# moves them to IP B or changes the set of ports on the current client IP.
check_managed_compose() {
    [[ ! -L $NODE_DIR/compose.yaml ]] || die 'compose.yaml не должен быть символической ссылкой'
    render_compose > "$WORK_DIR/expected.yaml"
    cmp -s "$WORK_DIR/expected.yaml" "$NODE_DIR/compose.yaml" || die 'compose.yaml отличается от управляемой конфигурации. Изменения отменены.'
    check_compose_owner
}

publish_ports() {
    local live=$1 switching=$2
    render_compose > "$WORK_DIR/compose.yaml"
    if ! cmp -s "$WORK_DIR/compose.yaml" "$NODE_DIR/compose.yaml"; then
        warn 'Пересоздание RemnaNode прервёт активные подключения.'
        deploy_node
        if [[ $live == true ]]; then wait_xray; fi
    fi
    verify_install
    if [[ $ONLY == replace-ip ]]; then
        if [[ $live == true ]]; then
            check_xray_process
            check_inbound_listeners
            reconcile_outbounds check
        fi
        if [[ -n $SOCKS_GATEWAY ]]; then verify_psiphon "$SOCKS_GATEWAY"; fi
        return
    fi
    if [[ -n $SOCKS_GATEWAY ]]; then
        if ((switching)); then
            install_psiphon
            SOCKS_GATEWAY=$(<"$STATE_DIR/psiphon.gateway")
        else
            verify_psiphon "$SOCKS_GATEWAY"
        fi
        sync_local_outbounds "$STATE_DIR/xray-profile.json"
    fi
    if [[ $live != true ]]; then
        live=$(docker exec remnanode /command/s6-svstat -o up /run/service/xray)
        [[ $live == true || $live == false ]] || die 'Не удалось определить состояние Xray.'
    fi
    if [[ $live == true ]]; then
        check_xray_process
        check_inbound_listeners
    elif ((${#INBOUNDS[@]} + ${#LOCAL_INBOUNDS[@]})); then
        warn 'Xray ещё не запущен. Слушатели не проверены: после назначения профиля выполните remnainstall --check.'
    fi
    reconcile_outbounds apply
}

rollback_publications() {
    if [[ -s $WORK_DIR/previous.yaml && ! -e $WORK_DIR/rollback.done ]]; then
        (rollback_deploy 1) || :
    fi
    if [[ -s $WORK_DIR/previous.gateway ]]; then
        restore_file "$WORK_DIR/previous.gateway" "$STATE_DIR/psiphon.gateway" 600 || :
        if [[ -s $WORK_DIR/previous.psiphon ]]; then
            if ! restore_file "$WORK_DIR/previous.psiphon" /etc/default/vps-psiphon 600 ||
               ! systemctl restart vps-psiphon.service; then
                warn 'Проверьте восстановление Psiphon.'
            fi
        fi
    fi
    if ((settings_committed)); then restore_file "$settings_backup" "$STATE_DIR/settings.conf" 600; fi
    if ((summary_committed)); then restore_file "$summary_backup" "$STATE_DIR/panel-summary.md" 600; fi
}

commit_publications() {
    render_summary > "$WORK_DIR/summary.new"
    settings > "$WORK_DIR/settings.new"
    mv -f "$WORK_DIR/settings.new" "$STATE_DIR/settings.conf"
    settings_committed=1
    mv -f "$WORK_DIR/summary.new" "$STATE_DIR/panel-summary.md"
    summary_committed=1
}

stage_publications() {
    install -m 600 "$STATE_DIR/settings.conf" "$settings_backup"
    install -m 600 "$STATE_DIR/panel-summary.md" "$summary_backup"
}

change_ports() (
    local old=$INBOUND_PORTS settings_committed=0 summary_committed=0 live confirmed='' switching=0
    local settings_backup=$WORK_DIR/settings.old summary_backup=$WORK_DIR/summary.old
    if [[ -e $SHAPER_DIR && $INBOUND_PORTS != "$NEW_INBOUND_PORTS" ]]; then
        die 'Перед сменой портов снимите лимит: --only shaper --limit off. После переноса задайте его снова.'
    fi
    check_managed_compose
    verify_node_image
    check_local_mount
    render_local_outbounds > "$WORK_DIR/expected-outbounds.json"
    cmp -s "$WORK_DIR/expected-outbounds.json" "$NODE_DIR/xray-local/$LOCAL_OUTBOUNDS" ||
        die 'Файл локальных выходов отличается от сохранённого состояния. Сначала проверьте xray-local и --only psiphon.'
    live=$(docker exec remnanode /command/s6-svstat -o up /run/service/xray)
    [[ $live == true || $live == false ]] || die 'Не удалось определить состояние Xray.'
    if [[ $old != "$NEW_INBOUND_PORTS" && ( $old == host || $NEW_INBOUND_PORTS == host ) ]]; then
        switching=1
        if [[ $NEW_INBOUND_PORTS == host ]]; then
            preflight_host_transition "$live"
        else
            warn 'Возврат к bridge: для публикаций нужен listen=0.0.0.0 внутри контейнера. Не меняйте на wildcard до выхода из host.'
        fi
        if (( ! NON_INTERACTIVE )); then
            choose confirmed 'Сменить сеть и пересоздать RemnaNode с разрывом подключений?' нет
            if ((!confirmed)); then log 'Изменения отменены.'; return; fi
        fi
    fi
    INBOUND_PORTS=$NEW_INBOUND_PORTS
    validate_settings
    # When leaving host, the current Xray still owns the target sockets.
    # Docker validates the new bindings after stopping it, under rollback.
    if [[ $old != host ]]; then check_free_inbounds "$old"; fi
    if ((switching)) && [[ -n $SOCKS_GATEWAY ]]; then
        install -m 600 "$STATE_DIR/psiphon.gateway" "$WORK_DIR/previous.gateway"
    fi
    stage_publications
    trap 'rollback_publications' EXIT
    publish_ports "$live" "$switching"
    commit_publications
    trap - EXIT
    show_summary
)

# Docker cannot change host_ipv4 on an existing bridge. Keep its exact private
# subnet and gateway (including the Psiphon listener), not Docker's next pool.
prepare_management_move() {
    check_free_binding "$NEW_MGMT_IP" "$NODE_PORT/tcp"
    if [[ $INBOUND_PORTS != host ]]; then capture_node_bridge; fi
}

capture_node_bridge() {
    local peers network=${NAME}_exit
    peers=$(docker ps -a --filter "network=$network" --format '{{.Names}}')
    [[ -z $peers || $peers == remnanode ]] || die "В сети $network есть другие контейнеры. Перенос отменён."
    docker network inspect "$network" | python3 -I -c '
import ipaddress, json, sys
network, old, gateway, ws = sys.argv[1:]
[n] = json.load(sys.stdin)
options = {"com.docker.network.host_ipv4": old}
if ws == "0":
    options["com.docker.network.bridge.name"] = "remna-node0"
ipam = n["IPAM"]
if (n["Name"] != network or n["Driver"] != "bridge" or n["Options"] != options or
    n["Internal"] or n["EnableIPv6"] or ipam["Driver"] != "default" or len(ipam["Config"]) != 1 or
    any(c["Name"] != "remnanode" for c in n["Containers"].values())):
    sys.exit("Изменена сеть Docker или к ней подключён чужой контейнер. Перенос отменён.")
[pool] = ipam["Config"]
if set(pool) != {"Subnet", "Gateway"} or (gateway and pool["Gateway"] != gateway):
    sys.exit("Проверьте подсеть и шлюз Docker перед сменой IP A.")
print(ipaddress.IPv4Network(pool["Subnet"]), ipaddress.IPv4Address(pool["Gateway"]))
' "$network" "$MGMT_IP" "$SOCKS_GATEWAY" "$WS" > "$WORK_DIR/bridge"
}

rebuild_node_bridge() {
    local address=$1 network=${2}_exit target=${3}_exit subnet gateway id owner
    local -a options=()
    read -r subnet gateway < "$WORK_DIR/bridge" || return 1
    if ((!WS)); then options+=(--opt com.docker.network.bridge.name=remna-node0); fi
    # Rollback can run after removal but before recreation. Never remove a
    # foreign network that has appeared under the same name in the meantime.
    if owner=$(docker network inspect -f '{{.Id}} {{index .Labels "com.docker.compose.project"}}:{{index .Labels "com.docker.compose.network"}}' "$network" 2>/dev/null); then
        [[ ${owner#* } == remna-node:egress ]] || return 1
        id=${owner%% *}
        compose rm --stop --force remnanode || return 1
        docker network rm "$id" >/dev/null || return 1
    fi
    docker network create --driver bridge --subnet "$subnet" --gateway "$gateway" \
        --label com.docker.compose.project=remna-node --label com.docker.compose.network=egress \
        --opt "com.docker.network.host_ipv4=$address" "${options[@]}" "$target" >/dev/null
}

publish_management_ip() {
    local state
    render_compose > "$WORK_DIR/compose.yaml"
    deploy_node
    verify_install
    if [[ -n $SOCKS_GATEWAY ]]; then verify_psiphon "$SOCKS_GATEWAY"; fi
    # A fresh container may be waiting for the panel to learn its new API
    # address. Rolling back to the revoked A would prevent that reconnection.
    state=$(docker exec remnanode /command/s6-svstat -o up,exitcode,signum /run/service/xray)
    case $state in
        'true '*)
            if ((WS)); then
                if ! wait_listener "$WS_PORT" 10 || ! wait_listener "$TCP_PORT" 10; then die 'Xray не восстановил входы WS/TCP.'; fi
                check_ws_upgrade
            else
                check_inbound_listeners
            fi
            reconcile_outbounds check ;;
        'false 0 -1'|'false -1 -1')
            OUTBOUND_STATE=waiting
            warn 'Xray ещё не запущен. Клиентский вход не проверен: обновите адрес ноды в панели и выполните --check.' ;;
        *) die "Ошибка Xray после смены IP A (s6: $state). Проверьте журнал ноды." ;;
    esac
}

primary_ipv4() {
    ip -4 route get 1.1.1.1 | awk -v dev="$IFACE" '
        {for(i=1;i<NF;i++){if($i=="dev") d=$(i+1); if($i=="src") a=$(i+1)}}
        END{if(d==dev) print a}'
}

# A must already be locally assigned. SSH is a guard, not proof of ownership.
plan_source_route() {
    local target=$1 primary=$2 local_ip info observed
    read -r _ _ local_ip _ <<< "${SSH_CONNECTION:-}"
    valid_node_ip "$target" || die 'Некорректный новый IP A.'
    [[ -z $local_ip || $local_ip == "$target" ]] || die "Подключитесь по SSH к IP A ($target) или используйте консоль провайдера."
    info=$(address_info "$target")
    [[ $info == "$IFACE "* && $info != *$'\n'* ]] || die "Нужна единственная привязка IP A $target на $IFACE. Проверьте ip -br -4 addr."
    if [[ $target != "$primary" || $OVERRIDE_SOURCE == 1 ]]; then
        [[ $CLIENT_IFACE == "$IFACE" && -z $ROUTING$CLIENT_GATEWAY ]] || die 'Переопределение исходного IPv4 доступно только на одной карте.'
        warn "Linux выбирает $primary. Будет закреплён src $target для исходящего IPv4 всей VPS через $IFACE. Шлюз не меняется."
        if [[ $OVERRIDE_SOURCE != 1 ]]; then
            if ((NON_INTERACTIVE)); then die 'Для смены источника явно укажите --override-source с --mgmt-ip.'; fi
            choose OVERRIDE_SOURCE 'Переопределить исходящий IPv4 сейчас и при загрузке? Нужен доступ к консоли VPS' нет
            if ((!OVERRIDE_SOURCE)); then return; fi
        fi
        observed=$(curl -q --noproxy '*' --interface "$target" -4fsS --max-time 10 https://checkip.amazonaws.com) ||
            die "Нет подтверждённого выхода с $target. Маршрут не изменён."
        [[ $observed == "$target" ]] || die "Внешний адрес не совпал с $target. Проверьте NAT у провайдера."
    fi
}

plan_management_ip() {
    local local_ip primary target info
    read -r _ _ local_ip _ <<< "${SSH_CONNECTION:-}"
    if [[ -n $local_ip && $NETWORK_MODE == dual && ( $local_ip == "$CLIENT_IP" || $local_ip == "$SECOND_IP" ) ]]; then
        die 'Для замены подключитесь по SSH к IP A, не к клиентскому адресу, или используйте консоль провайдера.'
    fi
    primary=$(primary_ipv4) || die 'Не найден основной маршрут IPv4. Проверьте сеть у хостера.'
    valid_node_ip "$primary" || die "Не найден основной исходящий IPv4 на $IFACE. Сначала настройте сеть в ОС."
    target=${NEW_MGMT_IP:-$primary}
    if [[ -z $NEW_MGMT_IP && $NETWORK_MODE == dual && ( $primary == "$CLIENT_IP" || $primary == "$SECOND_IP" ) ]]; then
        target=$MGMT_IP
        if [[ -z $(address_info "$target") ]]; then
            die 'Linux выбирает клиентский IP, а прежнего A нет в ОС. Укажите новый A через --mgmt-ip или мастер 6 → 4.'
        fi
    fi
    if [[ ( $target == "$CLIENT_IP" && $NETWORK_MODE == dual ) || $target == "$SECOND_IP" ]]; then
        die 'IP B должен отличаться от основного IP A. Проверьте исходящий маршрут.'
    fi
    [[ $target != "$SOCKS_GATEWAY" ]] || die 'IP A не должен совпадать со шлюзом Psiphon.'
    plan_source_route "$target" "$primary"
    if [[ $OVERRIDE_SOURCE == 0 ]]; then return; fi
    if [[ $target == "$MGMT_IP" ]]; then
        if [[ -n $NEW_MGMT_IP && $OVERRIDE_SOURCE != 1 ]]; then die 'Этот IP A уже сохранён и используется для выхода. При смене B не указывайте его повторно.'; fi
        NEW_MGMT_IP=''
        return
    fi
    if [[ -z $NEW_MGMT_IP ]]; then
        warn "Сохранённый IP A: $MGMT_IP. Основной IP в ОС: $target ($IFACE)."
        if ((NON_INTERACTIVE)); then die "Для совместной замены подтвердите новый A: добавьте --mgmt-ip $target"; fi
        choose adopt 'Заменить также IP A для API и DIRECT? Контейнер будет пересоздан' нет
        if ((!adopt)); then return; fi
        NEW_MGMT_IP=$target
    fi
    if [[ $NETWORK_MODE == single ]]; then
        info=$(address_info "$target")
        new_ip=$target new_prefix=${info#* }
    fi
    if [[ $OVERRIDE_SOURCE != 1 ]]; then MGMT_IP=$target verify_host_egress; fi
    log "IP A: $MGMT_IP → $target ($IFACE). API: $target:$NODE_PORT, выход DIRECT: $target."
    warn 'Разрешите порт API на новом A только для панели. Укажите новый Address ноды в панели, иначе Xray может ждать профиль.'
}

check_client_ip() {
    [[ $NETWORK_MODE == dual ]] || return 0
    [[ $CLIENT_IP != "$CLIENT_GATEWAY" && $CLIENT_IP != "$SOCKS_GATEWAY" ]] || die 'IP B не должен совпадать со шлюзом.'
    python3 -I - "$CLIENT_IP/$CLIENT_PREFIX" "$CLIENT_IFACE" "$MGMT_IP" "$IFACE" <<'PY'
import ipaddress, json, subprocess, sys

candidate, dev, management, primary = sys.argv[1:]
address = ipaddress.IPv4Interface(candidate)
network = address.network
if network.prefixlen < 31 and address.ip in (network.network_address, network.broadcast_address):
    sys.exit('Указан адрес сети или broadcast вместо IP B.')
links = json.loads(subprocess.check_output(['ip', '-j', '-4', 'addr', 'show']))
if not any(link['ifname'] == dev for link in json.loads(subprocess.check_output(['ip','-j','link','show']))):
    sys.exit('Сохранённая сетевая карта IP B отсутствует.')
for route in json.loads(subprocess.check_output(['ip','-j','-4','route','show','table','all'])):
    if any(hop.get('gateway') == str(address.ip) for hop in [route, *route.get('nexthops', [])]):
        sys.exit('Нельзя назначить адрес действующего шлюза как IP B.')
for link in links:
    for item in link['addr_info']:
        if item['local'] == management and link['ifname'] == primary:
            current = ipaddress.IPv4Interface(f"{management}/{item['prefixlen']}")
            if current.network.overlaps(network) and not (network == current.network or network.prefixlen == 32):
                sys.exit('Подсеть нового IP B пересекается с подсетью A с другим префиксом. Проверьте параметры провайдера.')
PY
}

# On a dual node the address unit is already active. Its ExecStop reads the
# address from the loaded unit, so stop it *before* reloading a changed file.
check_address_owner() {
    local file
    render_address_unit > "$WORK_DIR/address.old"
    if [[ ! -f $address_unit || -L $address_unit ]] || ! cmp -s "$address_unit" "$WORK_DIR/address.old"; then
        die 'remna-address.service не совпадает с сохранённой схемой. Файлы не изменены.'
    fi
    for file in "${owned[@]:1}"; do
        if [[ ! -f $file || -L $file ]] || ! cmp -s "$file" "$WORK_DIR/address-dependency.conf"; then
            die "Проверьте $file: нужна управляемая зависимость Wants=remna-address.service."
        fi
    done
    if [[ -n $(systemctl show -p DropInPaths --value remna-address.service) ]] ||
       [[ $(systemctl show -p FragmentPath --value remna-address.service) != "$address_unit" ]]; then
        die 'Служба remna-address переопределена вручную. Автоматическая замена отменена.'
    fi
    if [[ $WS == 0 && $CLIENT_IFACE != "$IFACE" ]]; then
        if [[ ! -f $STATE_DIR/reply-policy || -L $STATE_DIR/reply-policy ]] || ! cmp -s "$STATE_DIR/reply-policy" "$WORK_DIR/reply-policy"; then
            die 'Проверьте управляемую reply-policy.'
        fi
    fi
    systemctl is-enabled --quiet remna-address.service || die 'remna-address.service не включена в автозапуск.'
}

rollback_node_ips() {
    local status=$1
    trap - EXIT
    if ((status == 0)); then exit 0; fi
    set +e
    warn "Перенос не завершён. Восстанавливаю прежнюю конфигурацию (A: $old_mgmt, вход: $old_ip)."
    if [[ -d $WORK_DIR/old-shaper ]]; then
        systemctl stop remna-shaper.service
        if ! mv -T "$SHAPER_DIR" "$WORK_DIR/rejected-shaper" || ! mv -T "$WORK_DIR/old-shaper" "$SHAPER_DIR"; then
            warn 'Не удалось вернуть файлы шейпера.'
        fi
    fi
    if ((service_started)); then
        if ((replacing)); then
            systemctl stop remna-address.service || warn 'Проверьте остановку службы нового адреса.'
        else
            systemctl disable --now remna-address.service >/dev/null 2>&1 || warn 'Не удалось остановить remna-address.service'
        fi
    fi
    if ((unit_installed)); then
        if ((replacing)); then
            restore_file "$WORK_DIR/address.old" "$address_unit" 644
            if ((EDIT_INSTALL)); then
                restore_file "$WORK_DIR/before/address-dependency.conf" "$docker_dropin" 644
                if ((WS)); then restore_file "$WORK_DIR/before/address-dependency.conf" "$nginx_dropin" 644; fi
                systemctl enable remna-address.service || warn 'Проверьте автозапуск службы IP B.'
            fi
        else
            rm -f -- "$address_unit" "$docker_dropin"
            if ((WS)); then rm -f -- "$nginx_dropin"; fi
            if [[ -f $WORK_DIR/reply-policy ]]; then rm -f -- "$STATE_DIR/reply-policy"; fi
        fi
        systemctl daemon-reload || warn 'Не удалось перечитать systemd после отката'
    fi
    rollback_routing
    if ((replacing && service_started && was_active)); then
        if [[ $(address_info "$old_ip") == "$old_iface $old_prefix" ]]; then
            systemctl start remna-address.service || warn 'Проверьте восстановление remna-address.service.'
        else
            warn 'Старый IP B отсутствует в ОС. Проверьте выделение адреса у провайдера.'
        fi
    fi
    if ((shaper_moved)); then
        systemctl start remna-shaper.service || warn 'Проверьте восстановление шейпера.'
    fi
    if ((configs_installed)); then
        if ((!nginx_active)); then systemctl stop nginx; fi
        if ((EDIT_INSTALL)); then restore_file "$WORK_DIR/before/nginx.conf" /etc/nginx/nginx.conf 644; fi
        install -m 644 "$http_backup" "$http_conf"
        install -m 644 "$stream_backup" "$stream_conf"
        if ((nginx_active)) && { ! nginx -t || ! systemctl reload nginx; }; then
            warn 'Не удалось вернуть старые конфиги nginx. Проверьте nginx -t.'
        fi
    fi
    rollback_publications
    if ((EDIT_INSTALL)); then
        if ((WS)); then restore_file "$WORK_DIR/old-profile" "$STATE_DIR/xray-profile.json" 600; fi
        if [[ ! -e $WORK_DIR/was-tuned ]]; then rm -f -- "$STATE_DIR/limits.enabled"; fi
    fi
    if [[ $MGMT_IP != "$old_mgmt" && -z $(address_info "$old_mgmt") ]]; then
        warn 'Хостер уже снял прежний A. Скрипт не назначает его заново; старый API может быть недоступен.'
    fi
    if ((address_added)); then
        ip address del "$new_ip/$new_prefix" dev "$CLIENT_IFACE" 2>/dev/null ||
            warn "Не удалось удалить добавленный $new_ip/$new_prefix с интерфейса $CLIENT_IFACE"
    fi
    if ((WS && !replacing && !EDIT_INSTALL)); then warn "Если DNS уже указывает на $new_ip, верните обе A-записи на $MGMT_IP."; fi
    exit "$status"
}

plan_client_ip() {
    local info existing_prefix
    valid_node_ip "$new_ip" || die 'некорректный новый IP B'
    [[ $new_ip != "$MGMT_IP" && $new_ip != "$NEW_MGMT_IP" ]] || die 'IP B должен отличаться от IP A'
    [[ $new_ip != "$old_ip" ]] || die 'Этот IP B уже сохранён. Для диагностики используйте --check.'
    info=$(address_info "$new_ip")
    [[ $info != *$'\n'* ]] || die 'Новый IP найден на нескольких интерфейсах.'
    read -r existing_iface existing_prefix <<< "$info"
    if ((replacing)) && [[ -n $existing_iface && $existing_iface != "$old_iface" ]]; then
        die "Новый адрес находится на $existing_iface, ожидался $old_iface. Для смены сетевой карты сначала настройте сеть отдельно."
    fi
    if [[ -n $existing_iface ]]; then
        if [[ -n $new_prefix && $new_prefix != "$existing_prefix" ]]; then
            die "IP B уже настроен как /$existing_prefix"
        fi
        new_prefix=$existing_prefix
    elif [[ -z $new_prefix ]]; then
        if ((replacing && !NON_INTERACTIVE)); then
            prompt new_prefix 'Префикс нового IP B от провайдера (1–32)'
        else
            die 'укажите --client-prefix N для IP B по данным провайдера'
        fi
    fi
    [[ $new_prefix =~ ^([1-9]|[12][0-9]|3[0-2])$ ]] || die 'префикс IP B: 1–32'
    if ((replacing)); then
        log "IP B: $old_ip/$old_prefix → $new_ip/$new_prefix ($old_iface). API и выход: ${NEW_MGMT_IP:-$MGMT_IP}."
        if [[ -z $existing_iface ]]; then warn 'Используйте только адрес, выделенный и направленный провайдером на эту VPS.'; fi
    fi
}

# B is an address in a managed unit, not the first non-A address on a NIC.
# Match the entire file; never source it or execute a command extracted from it.
sync_client_address() {
    local cidr
    if [[ $NETWORK_MODE == single ]]; then
        CLIENT_IP=$MGMT_IP
        cidr=$(address_info "$CLIENT_IP")
        [[ $cidr == "$IFACE "* && $cidr != *$'\n'* ]] || die "Нужна единственная привязка IP A на $IFACE."
        CLIENT_PREFIX=${cidr#* }
        return
    fi
    [[ -f $address_unit && ! -L $address_unit ]] || die 'Не найден управляемый remna-address.service.'
    while read -r cidr; do
        CLIENT_IP=${cidr%/*} CLIENT_PREFIX=${cidr#*/}
        [[ $CLIENT_IP != "$MGMT_IP" ]] || continue
        if cmp -s "$address_unit" <(render_address_unit); then return 0; fi
    done < <(ip -o -4 addr show dev "$CLIENT_IFACE" scope global | awk '{print $4}')
    CLIENT_IP=$old_ip CLIENT_PREFIX=$old_prefix
    if cmp -s "$address_unit" <(render_address_unit); then
        die "remna-address.service всё ещё ожидает прежний B $old_ip/$old_prefix на $CLIENT_IFACE."
    fi
    die "remna-address.service изменена или не соответствует ни одному IPv4 на $CLIENT_IFACE."
}

# Only accept a fully converged installation. An old template is useful for
# diagnosis, never permission to deploy a new one during sync.
check_ip_file() {
    local file=$1
    shift
    [[ -f $file && ! -L $file ]] || die "Нужен обычный файл: $file"
    "$@" > "$WORK_DIR/ip.expected"
    if cmp -s "$file" "$WORK_DIR/ip.expected"; then return; fi
    MGMT_IP=$old_mgmt CLIENT_IP=$old_ip CLIENT_PREFIX=$old_prefix "$@" > "$WORK_DIR/ip.previous"
    if cmp -s "$file" "$WORK_DIR/ip.previous"; then
        die "$file всё ещё настроен на прежний IP. Перенос не завершён."
    fi
    die "$file не совпадает ни с прежним, ни с новым шаблоном. Проверьте ручные изменения."
}

check_sync_files() {
    local -a owned=("$address_unit" "$docker_dropin")
    check_ip_file "$NODE_DIR/compose.yaml" render_compose
    check_compose_owner
    if ((WS)); then
        owned+=("$nginx_dropin")
        check_ip_file "$http_conf" render_http
        check_ip_file "$stream_conf" render_stream
        check_ip_file /etc/nginx/nginx.conf render_main_nginx tls
    elif [[ $INBOUND_PORTS == host ]]; then
        check_ip_file "$NODE_DIR/xray-local/bind-api.cjs" render_api_bind
    fi
    if [[ $NETWORK_MODE == dual ]]; then
        render_address_dependencies "$WORK_DIR"
        check_address_owner
        [[ $(systemctl show -p NeedDaemonReload --value remna-address.service) == no ]] ||
            die 'Загруженная remna-address.service отличается от файла на диске.'
    fi
    if [[ -e $SHAPER_DIR || -L $SHAPER_DIR || -e $SHAPER_UNIT || -L $SHAPER_UNIT ]]; then
        check_shaper_owner
        load_shaper_limit
        render_shaper "$WORK_DIR/sync-shaper"
        diff --no-dereference -qr --exclude='*.o' "$WORK_DIR/sync-shaper" "$SHAPER_DIR" >/dev/null ||
            die 'Файлы шейпера не соответствуют адресу или сохранённой политике.'
        shaper_status
    fi
}

verify_synced_node() {
    verify_node_image
    if [[ $INBOUND_PORTS == host ]]; then
        docker exec remnanode sh -ec 'test "$REMNA_API_IP" = "$1" && test "$REMNA_CLIENT_IP" = "$2"' _ "$MGMT_IP" "$CLIENT_IP" ||
            die 'В контейнере host сохранены другие IP A/B.'
    else
        capture_node_bridge
        [[ $(docker inspect -f '{{range $name, $net := .NetworkSettings.Networks}}{{$name}}{{end}}' remnanode) == "${NAME}_exit" ]] ||
            die 'Контейнер подключён не к выделенной сети ноды.'
    fi
    if ((WS)); then
        ss -H -ltnp | awk -v ip="$CLIENT_IP" '/"nginx"/ {seen[$4]=1} END {exit !(seen[ip ":80"] && seen[ip ":443"])}' ||
            die "nginx ещё не слушает $CLIENT_IP на портах 80 и 443."
    fi
    verify_host_egress
    verify_install
}

sync_node_ips() (
    local backup ssh_ip
    section 'Синхронизация сохранённых IP без перезапуска'
    begin_network_change
    old_mgmt=$MGMT_IP old_ip=$CLIENT_IP old_prefix=$CLIENT_PREFIX
    settings_backup=$WORK_DIR/settings.conf summary_backup=$WORK_DIR/panel-summary.md
    [[ ! -L $STATE_DIR/panel-summary.md && -f $STATE_DIR/panel-summary.md ]] || die 'Нужен обычный файл сводки.'
    stage_publications
    render_summary > "$WORK_DIR/report.old"
    MGMT_IP=$(primary_ipv4)
    valid_node_ip "$MGMT_IP" || die "Не найден исходящий IPv4 на $IFACE. Проверьте маршрут."
    [[ -z $NEW_MGMT_IP || $MGMT_IP == "$NEW_MGMT_IP" ]] || die 'Указанный IP A не совпадает с исходящим адресом VPS.'
    read -r _ _ ssh_ip _ <<< "${SSH_CONNECTION:-}"
    [[ -z $ssh_ip || $ssh_ip == "$MGMT_IP" ]] || die "Подключитесь по SSH к IP A ($MGMT_IP) или через консоль провайдера."
    sync_client_address
    validate_settings
    check_client_ip
    ip_snapshot || die 'Синхронизация отменена: проверьте адреса и маршруты.'
    if [[ $MGMT_IP == "$old_mgmt" && $CLIENT_IP == "$old_ip" && $CLIENT_PREFIX == "$old_prefix" ]]; then
        check_sync_files
        verify_synced_node
        ok 'Адреса уже совпадают с настройками. Файлы не изменены.'
        return
    fi
    # A previous installer used a shorter list of maintenance actions.
    sed 's/second-ip|replace-ip|routing/second-ip|routing/' "$WORK_DIR/report.old" > "$WORK_DIR/report.legacy"
    if ! cmp -s "$summary_backup" "$WORK_DIR/report.old" && ! cmp -s "$summary_backup" "$WORK_DIR/report.legacy" &&
       ! cmp -s "$summary_backup" <(render_summary); then
        die 'Сводка panel-summary.md изменена. Не перезаписываю её.'
    fi
    log "IP A: $old_mgmt → $MGMT_IP. Вход: $old_ip/$old_prefix → $CLIENT_IP/$CLIENT_PREFIX."
    log 'После проверки конфигов, работающей ноды и внешнего IP изменятся только settings.conf и panel-summary.md.'
    if ! menu_confirm 'Сохранить эти IP с резервной копией без перезапуска ноды?'; then log 'Синхронизация отменена.'; return; fi
    check_sync_files
    verify_synced_node
    ip_snapshot > /dev/null || die 'Во время проверки изменилась сеть. Повторите синхронизацию.'
    if [[ -L $STATE_DIR/settings.conf || -L $STATE_DIR/panel-summary.md ]] ||
       ! cmp -s "$settings_backup" "$STATE_DIR/settings.conf" || ! cmp -s "$summary_backup" "$STATE_DIR/panel-summary.md"; then
        die 'Файлы состояния изменились во время проверки. Повторите синхронизацию.'
    fi
    backup=$(mktemp -d "$STATE_DIR/ip-backup.XXXXXXXX")
    mv "$settings_backup" "$summary_backup" "$backup/"
    settings_backup=$backup/settings.conf summary_backup=$backup/panel-summary.md
    log "Резервная копия: $backup"
    trap rollback_publications EXIT
    commit_publications
    trap - EXIT
    ok 'IP синхронизированы. Сеть и службы не перезапускались.'
    log 'Сверьте Address в панели и DNS клиентского входа, затем выполните remnainstall --check.'
)

# Keep the API, DIRECT and client bindings in a single transaction. EXIT needs
# the state after errexit unwinds locals, so rollback data lives in this subshell.
begin_network_change() {
    replacing=0 was_active=0 shaper_moved=0
    http_conf=/etc/nginx/conf.d/remna-node.conf
    stream_conf=/etc/nginx/stream-conf.d/remna-node.conf
    address_unit=/etc/systemd/system/remna-address.service
    nginx_dropin=/etc/systemd/system/nginx.service.d/remna-address.conf
    docker_dropin=/etc/systemd/system/docker.service.d/remna-address.conf
    address_added=0 unit_installed=0 service_started=0
    configs_installed=0 settings_committed=0 summary_committed=0
    http_backup=$WORK_DIR/second-ip.http.old
    stream_backup=$WORK_DIR/second-ip.stream.old
    settings_backup=$WORK_DIR/settings.old summary_backup=$WORK_DIR/summary.old
}

move_node_ips() (
    new_ip=${SECOND_IP:-$CLIENT_IP} new_prefix=$CLIENT_PREFIX
    old_ip=$CLIENT_IP old_prefix=$CLIENT_PREFIX old_iface=$CLIENT_IFACE old_mgmt=$MGMT_IP
    begin_network_change
    local existing_iface='' path confirm='' adopt='' live=false move_inbound=0 question
    local -a owned=("$address_unit" "$docker_dropin")
    if [[ $ONLY == replace-ip ]]; then
        replacing=1
        [[ -z $SECOND_IP || $NETWORK_MODE == dual ]] || die 'Замена B доступна только в dual. В single задайте --mgmt-ip для общего адреса.'
        # A change always affects Compose. If it is already different, do not
        # stop a live node or ask to recreate it before checking for a completed move.
        if [[ -n $NEW_MGMT_IP && $NEW_MGMT_IP != "$MGMT_IP" && -z $SECOND_IP$OVERRIDE_SOURCE &&
              -f $NODE_DIR/compose.yaml && ! -L $NODE_DIR/compose.yaml ]] && ! cmp -s "$NODE_DIR/compose.yaml" <(render_compose); then
            ((NON_INTERACTIVE == 0)) || die 'Проверьте перенесённую ноду в терминале: remnainstall --only sync-ip.'
            sync_node_ips
            return
        fi
        plan_management_ip
        if [[ $adopt == 0 || $OVERRIDE_SOURCE == 0 ]]; then log 'Изменения отменены.'; return; fi
        if [[ -z $NEW_MGMT_IP$SECOND_IP ]]; then
            if ((!NON_INTERACTIVE)) && ! menu_confirm "Закрепить исходящий IP A $MGMT_IP без пересоздания ноды?"; then log 'Изменения отменены.'; return; fi
            trap 'rollback_routing' EXIT
            configure_source_route
            verify_install
            commit_routing
            trap - EXIT
            return
        fi
    else
        [[ $NETWORK_MODE == single ]] || die 'Для замены существующего B используйте --only replace-ip.'
        [[ ! -e $SHAPER_DIR ]] || die 'Перед переходом с single снимите лимит: --only shaper --limit off.'
    fi
    if [[ -n $SECOND_IP ]]; then
        new_prefix=$SECOND_PREFIX
        plan_client_ip
    fi
    if [[ $new_ip != "$old_ip" ]]; then move_inbound=1; fi
    if ((replacing)); then
        if [[ -n $NEW_MGMT_IP || $INBOUND_PORTS == host ]] || ((${#INBOUNDS[@]})); then
            warn 'Пересоздание RemnaNode прервёт подключения.'
            if [[ $INBOUND_PORTS == host ]]; then warn 'В host нужен loopback или listen=env:REMNA_CLIENT_IP.'; fi
        fi
        if ((move_inbound)) && [[ -e $SHAPER_DIR || -e $SHAPER_UNIT ]]; then
            warn 'Шейпер будет перенесён. Счётчики квот начнутся заново.'
        fi
        if ((!NON_INTERACTIVE)); then
            question='Переключить вход на новый IP B? DNS и старый адрес останутся без изменений'
            if [[ -n $NEW_MGMT_IP ]]; then question='Применить новые адреса и пересоздать RemnaNode? DNS и панель не меняются'; fi
            choose confirm "$question" нет
            if ((!confirm)); then log 'Изменения отменены.'; return; fi
        fi
        if [[ -n $SECOND_IP ]] && systemctl is-active --quiet remna-address.service; then was_active=1; fi
        if ((move_inbound)) && [[ -e $SHAPER_DIR || -L $SHAPER_DIR || -e $SHAPER_UNIT || -L $SHAPER_UNIT ]]; then
            check_shaper_owner
            shaper_status
            load_shaper_limit
        fi
    fi
    systemctl is-active --quiet docker || die 'docker не запущен; переход отменён'
    if ((WS && move_inbound)); then
        owned+=("$nginx_dropin")
        [[ -s $http_conf && ! -L $http_conf && -s $stream_conf && ! -L $stream_conf ]] ||
            die 'не найдены конфиги nginx этой установки'
        if systemctl is-active --quiet nginx; then
            nginx_active=1
        elif [[ -n $NEW_MGMT_IP ]]; then
            nginx_active=0
        else
            die 'nginx не запущен; переход отменён'
        fi
        render_http > "$WORK_DIR/second-ip.http-single.expected"
        render_stream > "$WORK_DIR/second-ip.stream-single.expected"
        cmp -s "$http_conf" "$WORK_DIR/second-ip.http-single.expected" ||
            die 'конфиг nginx изменён вручную; переход отменён, чтобы не перезаписать правки'
        cmp -s "$stream_conf" "$WORK_DIR/second-ip.stream-single.expected" ||
            die 'stream-конфиг nginx изменён вручную; переход отменён'
        install -m 600 "$http_conf" "$http_backup"
        install -m 600 "$stream_conf" "$stream_backup"
    fi
    if [[ -n $NEW_MGMT_IP || $WS == 0 ]]; then
        check_managed_compose
        if ((replacing)); then
            verify_node_image
            render_local_outbounds > "$WORK_DIR/expected-outbounds.json"
            cmp -s "$WORK_DIR/expected-outbounds.json" "$NODE_DIR/xray-local/$LOCAL_OUTBOUNDS" || die 'Проверьте сохранённые локальные выходы.'
        fi
        if [[ -n $NEW_MGMT_IP ]]; then
            prepare_management_move
        else
            live=$(docker exec remnanode /command/s6-svstat -o up /run/service/xray)
            [[ $live == true || $live == false ]] || die 'Не удалось определить состояние Xray.'
            if ((replacing)); then check_local_mount; fi
        fi
    fi
    if ((!replacing)); then
        CLIENT_IFACE=${existing_iface:-$IFACE}
        if [[ $WS == 0 && $CLIENT_IFACE != "$IFACE" ]]; then owned+=("$STATE_DIR/reply-policy"); fi
        for path in "${owned[@]}"; do
            [[ ! -L $path && ! -e $path ]] || die "переход отменён: $path уже существует"
        done
    fi

    # Render all candidates before touching live services.
    if ((!replacing)); then NETWORK_MODE=dual; fi
    MGMT_IP=${NEW_MGMT_IP:-$MGMT_IP}
    CLIENT_IP=$new_ip
    CLIENT_PREFIX=$new_prefix
    validate_settings
    if [[ -n $SECOND_IP ]]; then check_client_ip; fi
    render_all "$WORK_DIR"
    if ((replacing)) && [[ -n $SECOND_IP ]]; then
        CLIENT_IP=$old_ip CLIENT_PREFIX=$old_prefix check_address_owner
        if [[ $CLIENT_IFACE == "$IFACE" && -n $ROUTING$CLIENT_GATEWAY ]]; then
            die 'Для одной сетевой карты не нужны --client-gateway и --configure-routing.'
        fi
        if [[ $WS == 0 && $CLIENT_IFACE != "$IFACE" && $was_active == 1 && -n $(address_info "$old_ip") ]]; then
            bash "$STATE_DIR/reply-policy" check "$old_ip" "$CLIENT_IFACE" || die 'Не подтверждена действующая политика ответов Docker для старого B.'
        fi
    fi
    stage_publications
    if (( ! WS && move_inbound )); then check_free_inbounds; fi
    if [[ -n $LIMIT ]]; then
        render_shaper "$WORK_DIR/shaper"
        build_shaper
    fi

    trap 'rollback_node_ips "$?"' EXIT
    if [[ $OVERRIDE_SOURCE == 1 ]]; then configure_source_route; fi
    if [[ -n $SECOND_IP && -z $existing_iface ]]; then
        ip address add "$new_ip/$new_prefix" dev "$CLIENT_IFACE"
        address_added=1
    fi
    [[ $(address_info "$new_ip") == "$CLIENT_IFACE $new_prefix" ]] || die 'не удалось подтвердить новый IP B и его префикс'
    if ((replacing)) && [[ $CLIENT_IFACE == "$IFACE" ]]; then
        ip -4 route get 1.1.1.1 | awk -v ip="$MGMT_IP" '{for (i=1;i<NF;i++) if ($i=="src" && $(i+1)==ip) ok=1} END {exit !ok}' ||
            die 'После добавления IP B основной исходящий адрес должен остаться IP A.'
    fi
    if [[ -n $SECOND_IP ]]; then
        if ((replacing)); then configure_routing "$old_ip/$old_prefix"; else configure_routing; fi
    elif [[ $CLIENT_IFACE != "$IFACE" ]]; then
        routing_plan check
    fi
    finish_routing_checks
    PHASE=$ONLY
    if [[ -z $SECOND_IP ]]; then
        if [[ $NETWORK_MODE == dual ]]; then
            systemctl is-active --quiet remna-address.service || die 'Служба IP B неактивна. Проверьте B или замените оба адреса вместе.'
        fi
    elif ((replacing)); then
        service_started=1
        systemctl stop remna-address.service
        unit_installed=1
        install -m 644 "$WORK_DIR/remna-address.service" "$address_unit"
        systemctl daemon-reload
        systemctl start remna-address.service
    else
        if ((WS)); then check_dns; fi
        unit_installed=1
        service_started=1
        install_address_service
    fi
    if [[ -n $LIMIT ]]; then
        shaper_moved=1
        configure_shaper
    fi

    if ((WS && move_inbound)); then
        configs_installed=1
        install -m 644 "$WORK_DIR/http.conf" "$http_conf"
        install -m 644 "$WORK_DIR/stream.conf" "$stream_conf"
        nginx -t
        if ((nginx_active)); then systemctl reload nginx; else systemctl start nginx; fi
    fi
    if [[ -n $NEW_MGMT_IP ]]; then
        publish_management_ip
    elif ((WS)); then
        verify_install
        check_ws_upgrade
    else
        publish_ports "$live" 0
    fi
    commit_publications
    commit_routing
    trap - EXIT
    if [[ -n $NEW_MGMT_IP ]]; then
        ok "IP A: $old_mgmt → $MGMT_IP. API и выход DIRECT проверены."
        warn "В панели укажите Address: $MGMT_IP, порт $NODE_PORT. После подключения панели: remnainstall --check."
    fi
    if ((replacing && move_inbound)); then
        ok "Клиентский вход: $old_ip → $CLIENT_IP."
        if ((WS)); then
            log "Переключите A-записи $WS_DOMAIN и $TCP_DOMAIN на $CLIENT_IP. После обновления DNS: remnainstall --check."
        else
            log 'Проверьте внешний прокси и профиль, обновите DNS или адрес подключения клиента. Затем: remnainstall --check.'
        fi
        warn "Старый адрес $old_ip не удалялся. Проверьте привязки в ОС перед его возвратом провайдеру."
    elif ((!replacing)); then
        ok 'Нода переведена на два IPv4: клиентский IP B, IP A остаётся для API и выхода.'
    fi
    show_summary
)

# Fetch the contents and their Git blob ID together. The exact file reviewed
# below is the one moved into place, even if main changes during the prompt.
fetch_cli() {
    local metadata=$WORK_DIR/installer.json
    curl -qfsS --proto '=https' --connect-timeout 10 --max-time 45 --max-filesize 2097152 \
        -H 'Accept: application/vnd.github+json' -o "$metadata" \
        'https://api.github.com/repos/nellex/remna-install/contents/install.sh?ref=main' ||
        die 'Не удалось загрузить установщик с GitHub. Локальная версия сохранена.'
    python3 -I - "$metadata" "$LOCAL_CLI" "$1" "$2" <<'PY'
import base64, hashlib, json, sys
from pathlib import Path

metadata, current, candidate = map(Path, sys.argv[1:4])
marker = sys.argv[4].encode() + b'\n'
try:
    item = json.loads(metadata.read_bytes())
    if item['type'] != 'file' or item['path'] != 'install.sh' or item['encoding'] != 'base64':
        sys.exit('GitHub не вернул содержимое install.sh.')
    body = base64.b64decode(item['content'].replace('\n', ''), validate=True)
    # Git uses SHA-1 to identify blobs; HTTPS authenticates the repository host.
    digest = hashlib.sha1(f'blob {len(body)}\0'.encode(), usedforsecurity=False)
    digest.update(body)
    if len(body) != item['size'] or digest.hexdigest() != item['sha']:
        sys.exit('Размер или Git ID загруженного файла не совпал. Обновление отменено.')
except (KeyError, TypeError, AttributeError, ValueError):
    sys.exit('Некорректный ответ GitHub. Локальная версия сохранена.')

if not body.startswith(b'#!/usr/bin/env bash\n') or not body.endswith(b'\n# End of remna-install\n') or b'\0' in body:
    sys.exit('Неполный или неверный установщик. Обновление отменено.')
installed = current.read_bytes()
# bash <(curl ...) consumes the stream preamble before saving the local CLI.
if installed == body or (installed.startswith(b'#!/usr/bin/env bash\n' + marker) and
                         installed.split(marker, 1)[1] == body.partition(b'\n' + marker)[2]):
    print('current')
else:
    candidate.write_bytes(body)
    print(digest.hexdigest()[:12])
PY
}

install_cli() (
    local target revision marker='# Managed by remna-install: remnainstall'
    if [[ -e $LOCAL_CLI || -L $LOCAL_CLI ]]; then
        if [[ -L $LOCAL_CLI || ! -f $LOCAL_CLI ]] || ! grep -Fxq "$marker" "$LOCAL_CLI"; then
            die "$LOCAL_CLI уже занят. Чужую команду не заменяю."
        fi
    fi
    [[ -f ${BASH_SOURCE[0]} ]] || die 'Запустите --only cli из локального файла install.sh.'
    (umask 022; mkdir -p /usr/local/bin)
    target=$(mktemp /usr/local/bin/.remnainstall.XXXXXXXX)
    trap 'rm -f -- "$target"' EXIT
    if [[ $ONLY == update-cli ]]; then
        [[ -f $LOCAL_CLI ]] || die 'Сначала установите локальную команду через --only cli.'
        log 'Проверяю install.sh · GitHub nellex/remna-install · main'
        revision=$(fetch_cli "$target" "$marker")
        if [[ $revision == current ]]; then ok 'Уже установлена актуальная версия remnainstall.'; return; fi
    else
        cat "${BASH_SOURCE[0]}" > "$target"
    fi
    if ! grep -Fxq "$marker" "$target" || ! grep -Fxq '# End of remna-install' "$target"; then
        die 'Неполная копия установщика.'
    fi
    bash -n "$target" || die 'Ошибка синтаксиса Bash. Локальная версия сохранена.'
    if [[ $ONLY == update-cli ]]; then
        log "Файл в main отличается (Git ID: $revision). Изменится только $LOCAL_CLI."
        if ! menu_confirm 'Заменить локальный remnainstall версией из main?'; then log 'Обновление отменено.'; return; fi
    fi
    chmod 755 "$target"
    mv -fT "$target" "$LOCAL_CLI"
    if [[ $ONLY == update-cli ]]; then
        ok 'remnainstall обновлён. Нода не перезапускалась.'
    else
        ok 'Локальное управление: remnainstall · проверка: remnainstall --check'
    fi
)

menu_items() {
    local i=1 item
    for item in "$@"; do
        printf '  %s%2d%s  %s\n' "$UI_MINT" "$i" "$UI_RESET" "$item"
        ((i+=1))
    done
}

menu_run() {
    # A reported mismatch is a valid result of the monitor, not an aborted action.
    local rc=0
    bash "$LOCAL_CLI" "$@" || rc=$?
    if ((rc != 0)) && [[ $rc != 2 || $* != '--only ip-monitor status' ]]; then
        warn 'Действие не завершено. Проверьте сообщение выше.'
    fi
}

menu_confirm() {
    local confirmed=''
    choose confirmed "$1" нет
    ((confirmed))
}

menu_network() {
    local action value prefix gateway
    local -a args
    menu_items 'Публикации Docker / host (без nginx)' 'Перейти с одного IPv4 на два' \
        'Заменить входящий IP B (dual)' 'Маршрутизация двух карт' 'Системный DNS' \
        'Заменить основной IP A (API и выход DIRECT)' 'Монитор IPv4 · адреса A/B и исходящий src' \
        'Синхронизировать настройки с действующими IP без перезапуска'
    prompt action 'Сеть (0 — назад)' 0
    case $action in
        0) return ;;
        1)
            log 'Нужен весь список. local:27443/tcp — для Caddy; host — сеть VPS; none — только API.'
            prompt value 'Новые публикации Xray (0 — отмена)' 0
            [[ $value != 0 ]] || return 0
            menu_confirm 'Изменить публикации? При смене пересоздаётся нода, соединения прервутся' || return 0
            menu_run --only ports --inbound-ports "$value" ;;
        2|3|4)
            if [[ $action != 4 ]]; then
                prompt value 'Новый клиентский IPv4 (0 — отмена)' 0
                [[ $value != 0 ]] || return 0
                prompt prefix 'Префикс 1–32 (auto — IP уже настроен)' auto
                if [[ $action == 3 ]]; then args=(--only replace-ip); else args=(--only second-ip); fi
                args+=(--client-ip "$value")
                if [[ $prefix != auto ]]; then args+=(--client-prefix "$prefix"); fi
            else
                args=(--only routing)
            fi
            prompt gateway 'Шлюз второй карты (auto — из ОС)' auto
            if [[ $gateway != auto ]]; then args+=(--client-gateway "$gateway"); fi
            if [[ $action != 3 ]]; then
                menu_confirm 'Изменить сеть? Возможен разрыв подключений. Нужен доступ к консоли VPS' || return 0
            fi
            menu_run "${args[@]}" ;;
        5) menu_confirm 'Проверить и настроить DNS на VPS?' || return 0; menu_run --only dns ;;
        6)
            log 'Укажите IP на карте VPS. Если Linux выбирает другой адрес, можно закрепить исходящий IP A.'
            log 'В single на него переедет и клиентский вход.'
            prompt value 'Новый IP A (0 — отмена)' 0
            [[ $value != 0 ]] || return 0
            menu_run --only replace-ip --mgmt-ip "$value" ;;
        7)
            menu_run --only ip-monitor status
            menu_items 'Следить в терминале' 'Включить фоновый монитор при загрузке' 'Отключить фоновый монитор'
            prompt value 'Монитор IPv4 (0 — назад)' 0
            case $value in
                0) return ;;
                1) menu_run --only ip-monitor watch ;;
                2) menu_run --only ip-monitor on ;;
                3) menu_run --only ip-monitor off ;;
                *) warn 'Выберите 1, 2, 3 или 0.' ;;
            esac ;;
        8) menu_run --only sync-ip ;;
        *) warn 'Выберите пункт сети из списка.' ;;
    esac
}

menu_components() {
    local action value
    local -a args
    menu_items 'WARP: регистрация или профиль wgcf' 'Psiphon: установить или исправить' \
        'Оптимизация сети и ZRAM' 'Ядро XanMod LTS' 'Журналы ноды' 'Перейти на общий профиль nginx'
    prompt action 'Компоненты (0 — назад)' 0
    case $action in
        0) return ;;
        1)
            prompt value 'Файл wgcf (auto — сохранённый WARP или регистрация)' auto
            args=(--only warp)
            if [[ $value != auto ]]; then args+=(--warp-profile "$value"); fi
            log 'https://www.cloudflare.com/application/terms/'
            menu_confirm 'Настроить WARP и принять условия Cloudflare?' || return 0 ;;
        2)
            args=(--only psiphon)
            if menu_confirm 'Разрешить замену ЧУЖОГО psiphon-out с разрывом его подключений? Обычно нет'; then
                args+=(--replace-psiphon)
            fi
            menu_confirm 'Установить или исправить Psiphon?' || return 0 ;;
        3)
            args=(--only optimize)
            if menu_confirm 'Включить ZRAM, если подходит VPS?'; then args+=(--zram); else args+=(--no-zram); fi
            menu_confirm 'Применить оптимизацию? Изменение лимитов пересоздаст контейнер' || return 0 ;;
        4)
            args=(--only xanmod)
            menu_confirm 'Установить XanMod LTS? Нужны снимок VPS и аварийная консоль' || return 0 ;;
        5|6)
            if [[ $action == 5 ]]; then args=(--only logs); else args=(--only profile); fi
            menu_confirm 'Применить изменения? Пересоздание контейнера прервёт подключения' || return 0 ;;
        *) warn 'Выберите компонент из списка.'; return ;;
    esac
    menu_run "${args[@]}"
}

menu_preview() (
    MODE=render
    load_settings "$STATE_DIR/settings.conf"
    validate_settings
    render_all "$1"
    ok "Базовые конфиги без дополнений: $1"
)

menu_installer() {
    local action value
    menu_items 'Обновить образ RemnaNode' 'Откатить образ' 'Собрать конфиги из настроек ноды' \
        'Повторить мастер установки' 'Справка по CLI' 'Обновить сам remnainstall (GitHub · main)'
    prompt action 'Установка (0 — назад)' 0
    case $action in
        0) return ;;
        1)
            prompt value 'Версия X.Y.Z, sha256:… или latest' latest
            if [[ $value == latest ]]; then menu_run --only update; else menu_run --only update --node-version "$value"; fi ;;
        2) menu_run --only rollback ;;
        3)
            prompt value 'Новый каталог для предпросмотра (0 — отмена)' 0
            [[ $value != 0 ]] || return 0
            [[ ! -e $value && ! -L $value ]] || { warn 'Нужен новый каталог.'; return; }
            menu_preview "$value" ;;
        4)
            menu_items 'Повторить с сохранёнными параметрами' 'Изменить параметры в мастере и переустановить'
            prompt value 'Повторная установка (0 — назад)' 0
            case $value in
                0) return ;;
                1)
                    menu_confirm 'Повторить установку с сохранёнными параметрами? Возможен перезапуск служб' || return 0
                    menu_run --install ;;
                2) menu_run --install --edit ;;
                *) warn 'Выберите 1, 2 или 0 для отмены.' ;;
            esac ;;
        5) menu_run --help ;;
        6)
            value=$(stat -c '%d:%i' "$LOCAL_CLI")
            menu_run --only update-cli
            # Reload only after atomic replacement, outside the child's lock.
            if [[ $(stat -c '%d:%i' "$LOCAL_CLI") != "$value" ]]; then exec bash "$LOCAL_CLI"; fi ;;
        *) warn 'Выберите пункт установки из списка.' ;;
    esac
}

menu_header() (
    local layout
    load_settings "$STATE_DIR/settings.conf"
    validate_settings
    if ((WS)); then layout='nginx · 443/tcp'; else layout="Xray · $INBOUND_PORTS"; fi
    printf '\n  %s%s%s  /  %s  /  %s\n\n' "$UI_BOLD" "$NAME" "$UI_RESET" "$NETWORK_MODE" "$layout"
    local snapshot
    if ! snapshot=$(ip_snapshot); then printf '%s\n\n' "$snapshot"; fi
    menu_items 'Сводка ноды' 'Проверить ноду' 'Шейпер · лимиты, белый список, внешние порты' \
        'Сеть · публикации Docker, IP, маршруты, DNS' 'Компоненты · WARP, Psiphon, система, логи' \
        'Установка · обновление, откат, конфиги, справка'
    if ((WS)); then
        printf '  %s 7%s  Проверить TCP/TLS\n  %s 8%s  Показать базовый профиль Xray\n' "$UI_MINT" "$UI_RESET" "$UI_MINT" "$UI_RESET"
    fi
    printf '  %s 0%s  Выход\n\n' "$UI_MINT" "$UI_RESET"
)

management_menu() {
    local action
    [[ $EUID == 0 ]] || die 'запустите remnainstall от root'
    [[ -t 1 ]] || die 'Для меню нужен терминал. Для команд используйте remnainstall --help.'
    banner
    # The menu holds no lock. Each action loads current state in its own process.
    while :; do
        menu_header
        prompt action 'Выберите действие' 0
        case $action in
            0) return ;;
            1) menu_run --summary ;;
            2) menu_run --check ;;
            3) menu_run --only shaper ;;
            4) menu_network ;;
            5) menu_components ;;
            6) menu_installer ;;
            7) menu_run --check-tcp ;;
            8) menu_run --profile ;;
            *) warn 'Выберите номер из списка.' ;;
        esac
    done
}

# Rebuild the old managed files from the saved values, without validating
# whether the provider still assigns the old addresses to this machine.
render_prior_install() (
    local key
    for key in "${SETTING_KEYS[@]}"; do printf -v "$key" '%s' "${prior[$key]}"; done
    validate_settings
    MODE=render LIMIT=''
    render_all "$WORK_DIR/before"
)

confirm_reinstall() {
    local key label changed=0
    section 'Повторная установка · изменения'
    for key in "${SETTING_KEYS[@]}"; do
        [[ ${prior[$key]} != "${!key}" ]] || continue
        case $key in
            MGMT_IP) label='IP A' ;; CLIENT_IP) label='IP клиентов' ;; CLIENT_PREFIX) label='Префикс' ;;
            NAME) label='Имя ноды' ;; NETWORK_MODE) label='Схема сети' ;;
            NODE_PORT|HTTP_PORT|WS_PORT|TCP_PORT) label=${PORT_LABELS[$key]} ;;
            *) label=$key ;;
        esac
        printf '  %s: %s → %s\n' "$label" "${prior[$key]}" "${!key}"
        changed=1
    done
    if ((!changed)); then log 'Сохранённые параметры ноды не изменены.'; fi
    if [[ $OVERRIDE_SOURCE == 1 ]]; then warn "Исходящий адрес всей VPS: $MGMT_IP через $IFACE."; fi
    if [[ $CLIENT_IP != "$old_ip" && -e $SHAPER_DIR ]]; then warn 'При переносе шейпера счётчики начнутся заново.'; fi
    warn 'Установка может прервать соединения. Адрес и порт в панели, профиль и DNS обновляете вы.'
    menu_confirm 'Применить показанные параметры и повторить установку?'
}

stage_reinstall() {
    local before=$WORK_DIR/before path
    local -a owned=("$address_unit" "$docker_dropin")
    render_prior_install
    stage_publications
    if ((TUNED)); then : > "$WORK_DIR/was-tuned"; fi
    if ((WS)); then
        owned+=("$nginx_dropin")
        install -m 600 "$STATE_DIR/xray-profile.json" "$WORK_DIR/old-profile"
        install -m 600 "$http_conf" "$http_backup"
        install -m 600 "$stream_conf" "$stream_backup"
        if systemctl is-active --quiet nginx; then nginx_active=1; else nginx_active=0; fi
        if [[ -L /var/www/$NAME || -L /var/www/$NAME/.well-known || -L /var/www/$NAME/.well-known/acme-challenge ]]; then
            die 'Каталог сайта не должен содержать символических ссылок.'
        fi
        protect_config "/var/www/$NAME/index.html" "$before/index.html"
        protect_config /etc/letsencrypt/renewal-hooks/deploy/remna-nginx "$before/renew-nginx"
    fi
    if [[ ${prior[NETWORK_MODE]} == dual ]]; then
        replacing=1
        if systemctl is-active --quiet remna-address.service; then was_active=1; fi
        NAME=${prior[NAME]} CLIENT_IP=$old_ip CLIENT_PREFIX=$old_prefix CLIENT_IFACE=$old_iface \
            IFACE=${prior[IFACE]} WORK_DIR=$before check_address_owner
        mv "$before/address.old" "$WORK_DIR/address.old"
    elif [[ $NETWORK_MODE == dual ]]; then
        for path in "${owned[@]}"; do [[ ! -e $path && ! -L $path ]] || die "Путь уже занят: $path"; done
    fi
    check_compose_owner
    if [[ $NAME != "${prior[NAME]}" ]] && docker network inspect "${NAME}_exit" >/dev/null 2>&1; then die 'Новое имя сети Docker уже занято.'; fi
    if [[ $MGMT_IP != "$old_mgmt" || $NODE_PORT != "${prior[NODE_PORT]}" ]]; then check_free_binding "$MGMT_IP" "$NODE_PORT/tcp"; fi
    if [[ $INBOUND_PORTS != host && ${prior[INBOUND_PORTS]:-} != host && ( $MGMT_IP != "$old_mgmt" || $NAME != "${prior[NAME]}" ) ]]; then
        NAME=${prior[NAME]} MGMT_IP=$old_mgmt capture_node_bridge
    fi
    if [[ -n $SOCKS_GATEWAY && $INBOUND_PORTS != "${prior[INBOUND_PORTS]:-}" && ( $INBOUND_PORTS == host || ${prior[INBOUND_PORTS]:-} == host ) ]]; then
        die 'Для переноса Psiphon между host и bridge сначала смените режим через Сеть → Публикации.'
    fi
    if [[ $INBOUND_PORTS == host && ${prior[INBOUND_PORTS]:-} != host ]]; then
        preflight_host_transition "$(docker exec remnanode /command/s6-svstat -o up /run/service/xray)"
    fi
    if [[ -e $SHAPER_DIR || -e $SHAPER_UNIT ]]; then
        check_shaper_owner
        CLIENT_IP=$old_ip CLIENT_IFACE=$old_iface load_shaper_limit
        select_shaper_ports
        if [[ $(<"$SHAPER_DIR/policy") != "$(shaper_scope) "* ]]; then
            render_shaper "$WORK_DIR/shaper"
            build_shaper
            shaper_moved_for_edit=1
        fi
    fi
    prepare_limits
    render_all "$WORK_DIR"
    prepare_secret
}

apply_reinstall_network() {
    if [[ $OVERRIDE_SOURCE == 1 ]]; then configure_source_route; fi
    if [[ $NETWORK_MODE == dual ]]; then
        if [[ -z $(address_info "$CLIENT_IP") ]]; then
            ip address add "$CLIENT_IP/$CLIENT_PREFIX" dev "$CLIENT_IFACE"
            address_added=1
        fi
        if ((replacing)); then configure_routing "$old_ip/$old_prefix"; else configure_routing; fi
    fi
    [[ $(primary_ipv4) == "$MGMT_IP" ]] || die 'Проверьте исходящий адрес после настройки входа.'
    finish_routing_checks
    # ExecStop removes live Docker reply rules. A name or port edit only
    # needs daemon-reload, not a stop/start of the unchanged address.
    if ((replacing)) && [[ $NETWORK_MODE == single || $CLIENT_IP != "$old_ip" || $CLIENT_PREFIX != "$old_prefix" || $CLIENT_IFACE != "$old_iface" ]]; then
        service_started=1
        systemctl stop remna-address.service
        if [[ $NETWORK_MODE == single ]]; then
            unit_installed=1
            systemctl disable remna-address.service
            rm -f -- "$address_unit" "$docker_dropin"
            if ((WS)); then rm -f -- "$nginx_dropin"; fi
            systemctl daemon-reload
        fi
    fi
    if [[ $NETWORK_MODE == dual ]]; then
        unit_installed=1
        if ((!was_active)); then service_started=1; fi
    fi
}

commit_reinstall() {
    settings > "$WORK_DIR/settings.new"
    mv -f "$WORK_DIR/settings.new" "$STATE_DIR/settings.conf"
    settings_committed=1
    commit_routing
    trap - EXIT
    ok "Параметры сохранены. Address: $MGMT_IP, порт $NODE_PORT. Клиентский вход: $CLIENT_IP."
    if [[ $MGMT_IP != "$old_mgmt" || $NODE_PORT != "${prior[NODE_PORT]}" ]]; then warn 'Обновите Address и порт ноды в панели.'; fi
    if [[ $CLIENT_IP != "$old_ip" ]]; then warn 'Обновите клиентский адрес или DNS. Прежние адреса из ОС не удалялись.'; fi
}

reinstall_node() {
    local primary
    old_mgmt=${prior[MGMT_IP]} old_ip=${prior[CLIENT_IP]} old_prefix=${prior[CLIENT_PREFIX]} old_iface=${prior[CLIENT_IFACE]}
    new_ip=$CLIENT_IP new_prefix=$CLIENT_PREFIX
    begin_network_change
    [[ $IFACE == "${prior[IFACE]}" ]] || die 'Для смены сетевой карты сначала настройте сеть VPS отдельно.'
    if [[ ${prior[NETWORK_MODE]} == dual && $old_iface != "$CLIENT_IFACE" ]]; then die 'Смена карты B требует отдельной настройки сети.'; fi
    if [[ ${prior[NETWORK_MODE]} == dual && $MGMT_IP == "$old_ip" ]]; then die 'Не используйте прежний клиентский B для управления. Нужен отдельный IP A.'; fi
    check_client_ip
    if [[ $NETWORK_MODE == dual && $CLIENT_IFACE != "$IFACE" && -z $(address_info "$CLIENT_IP") ]]; then
        die 'На второй карте закрепите клиентский адрес в ОС перед повторной установкой.'
    fi
    primary=$(primary_ipv4)
    valid_node_ip "$primary" || die "Не найден основной маршрут через $IFACE."
    plan_source_route "$MGMT_IP" "$primary"
    if [[ $OVERRIDE_SOURCE == 0 ]] || ! confirm_reinstall; then log 'Изменения отменены.'; return; fi
    if [[ $MGMT_IP != "$old_mgmt" && $OVERRIDE_SOURCE != 1 ]]; then verify_host_egress; fi
    PHASE=preflight
    stage_reinstall
    if ((WS)) && [[ $WS_DOMAIN != "${prior[WS_DOMAIN]}" || $TCP_DOMAIN != "${prior[TCP_DOMAIN]}" ]]; then check_dns; fi
    install_dependencies
    trap 'rollback_node_ips "$?"' EXIT
    apply_reinstall_network
    PHASE=dns
    system_dns apply
    if ((WS)); then configs_installed=1; fi
    install_core
    if ((shaper_moved_for_edit)); then
        shaper_moved=1
        configure_shaper
    fi
    summary_committed=1
    run_components
    finish_install
}

install_node() {
    if [[ $ONLY == ip-monitor ]]; then
        [[ $EUID == 0 ]] || die 'запустите remnainstall от root'
        if [[ $MONITOR_ACTION == on || $MONITOR_ACTION == off ]]; then
            PHASE=$ONLY
            open_session
            manage_ip_monitor
            return
        fi
        [[ -s $STATE_DIR/settings.conf ]] || die 'Нет сохранённых настроек ноды.'
        if [[ $MONITOR_ACTION == watch ]]; then watch_ips; return; fi
        if systemctl is-active --quiet remna-ip-monitor.service; then
            log 'Фоновый монитор активен. Журнал: journalctl -u remna-ip-monitor.service'
        else
            log 'Фоновый монитор не запущен.'
        fi
        monitor_snapshot || exit "$?"
        return
    fi
    open_session
    if [[ $ONLY == cli || $ONLY == update-cli ]]; then PHASE=$ONLY; install_cli; return; fi
    if [[ $MODE == check ]]; then check_node; return; fi
    if [[ $MODE == check-tcp ]]; then check_tcp; return; fi
    if [[ $ONLY == logs || $ONLY == profile ]]; then upgrade_node; return; fi
    if [[ $ONLY == update || $ONLY == rollback ]]; then PHASE=$ONLY; update_node_image; return; fi
    if [[ $ONLY == shaper ]]; then
        PHASE=shaper
        if [[ -z $LIMIT$WHITELIST$SHAPER_PORTS ]]; then prompt_shaper; fi
        if [[ -n $LIMIT$WHITELIST$SHAPER_PORTS ]]; then configure_shaper; fi
        return
    fi
    if [[ $ONLY == ports ]]; then PHASE=ports; change_ports; return; fi
    if [[ $ONLY == sync-ip ]]; then PHASE=$ONLY; sync_node_ips; return; fi
    if [[ $ONLY == second-ip || $ONLY == replace-ip ]]; then PHASE=$ONLY; move_node_ips; return; fi
    if [[ $ONLY == routing ]]; then
        configure_routing
        verify_install
        commit_routing
        return
    fi
    if [[ $ONLY == dns ]]; then
        PHASE=dns
        system_dns apply
        return
    fi
    if [[ $WS == 1 && ( $MODE == install || $ONLY == warp || $ONLY == psiphon ) && -s $STATE_DIR/panel-summary.md ]]; then
        if [[ ! -f $NODE_DIR/xray-local/$LOCAL_OUTBOUNDS ]] || ! grep -Fq "\"tag\": \"$WS_TAG\"" "$STATE_DIR/xray-profile.json"; then
            die 'Сначала выполните --only profile и назначьте общий профиль в панели. Порт и внешний путь WS сохранятся.'
        fi
    fi
    if [[ $ONLY == warp || $ONLY == psiphon ]]; then check_local_mount; fi
    select_components
    if ((EDIT_INSTALL)); then
        # Only the transaction knows its current PHASE. Let it report the
        # error once, then propagate its status without a second parent ERR.
        set +e
        (set -e; reinstall_node)
        exit "$?"
    fi
    if [[ $MODE == install ]]; then
        section 'Подготовка и установка'
        PHASE=preflight
        local initial_ws=$WS_DOMAIN initial_tcp=$TCP_DOMAIN
        prepare_limits
        render_all "$WORK_DIR"
        if ((WS)); then
            protect_config "/var/www/$NAME/index.html" "$WORK_DIR/index.html"
            protect_config /etc/letsencrypt/renewal-hooks/deploy/remna-nginx "$WORK_DIR/renew-nginx"
        fi
        if [[ $NETWORK_MODE == dual ]]; then
            cat > "$WORK_DIR/address-dependency-old.conf" <<'UNIT'
[Unit]
Requires=remna-address.service
After=remna-address.service
UNIT
            protect_config /etc/systemd/system/remna-address.service "$WORK_DIR/remna-address.service"
            if ((WS)); then protect_config /etc/systemd/system/nginx.service.d/remna-address.conf "$WORK_DIR/address-dependency.conf" "$WORK_DIR/address-dependency-old.conf"; fi
            protect_config /etc/systemd/system/docker.service.d/remna-address.conf "$WORK_DIR/address-dependency.conf" "$WORK_DIR/address-dependency-old.conf"
        fi
        if ! command -v python3 >/dev/null || ! command -v dig >/dev/null; then ensure_packages bind9-dnsutils python3; fi
        check_client_ip
        if [[ $CLIENT_IFACE != "$IFACE" && ( ! -x /usr/bin/curl || ! -s /etc/ssl/certs/ca-certificates.crt ) ]]; then
            ensure_packages curl ca-certificates
        fi
        configure_routing
        commit_routing
        PHASE=dns
        system_dns apply
        if ((WS)); then check_dns; fi
        PHASE=preflight
        if [[ $WS_DOMAIN != "$initial_ws" || $TCP_DOMAIN != "$initial_tcp" ]]; then
            stage_nginx_hosts "$WORK_DIR"
        fi
        prepare_secret
        settings > "$WORK_DIR/settings.conf"
        mv -f "$WORK_DIR/settings.conf" "$STATE_DIR/settings.conf"
    fi
    install_dependencies
    if [[ $MODE == install ]]; then install_core; fi
    run_components
    finish_install
}

main() {
    if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))) &&
        [[ ${1:-} != --help && ${1:-} != -h ]]; then
        die 'в этой версии Bash доступна только справка (--help). Запускайте установку на VPS с Debian 12/13 или Ubuntu 22.04+ amd64 (Bash 4.4+).'
    fi
    if [[ ${0##*/} == remnainstall && $# == 0 ]]; then
        init_ui
        management_menu
        return
    fi
    if [[ ${1:-} == --install ]]; then
        shift
        if [[ $# == 1 && $1 == --edit ]]; then EDIT_INSTALL=1; shift; fi
        (($# == 0)) || die '--install принимает только --edit для изменения сохранённых параметров'
    fi
    parse_args "$@"
    init_ui
    case $MODE in
        help) banner; usage ;;
        profile)
            if [[ -r $STATE_DIR/settings.conf && -f $STATE_DIR/settings.conf && ! -L $STATE_DIR/settings.conf ]]; then
                local requested_ws=$WS_PORT requested_tcp=$TCP_PORT
                WS_PORT='' TCP_PORT=''
                load_settings "$STATE_DIR/settings.conf"
                ((WS)) || die 'в режиме --no-ws нет базового профиля WS/TCP. Используйте свой профиль панели.'
                load_components
                validate_settings
                if [[ -n $requested_ws$requested_tcp ]]; then
                    WS_PORT=${requested_ws:-${PORT_DEFAULTS[WS_PORT]}}
                    TCP_PORT=${requested_tcp:-${PORT_DEFAULTS[TCP_PORT]}}
                    validate_ports WS_PORT TCP_PORT
                fi
            else
                WS_PORT=${WS_PORT:-${PORT_DEFAULTS[WS_PORT]}}
                TCP_PORT=${TCP_PORT:-${PORT_DEFAULTS[TCP_PORT]}}
                validate_ports WS_PORT TCP_PORT
            fi
            render_profile ;;
        summary)
            [[ -f $STATE_DIR/panel-summary.md && -s $STATE_DIR/panel-summary.md && ! -L $STATE_DIR/panel-summary.md ]] || die 'сохранённого отчёта успешной установки нет'
            cat "$STATE_DIR/panel-summary.md" ;;
        render)
            [[ ! -e $RENDER_DIR && ! -L $RENDER_DIR ]] || die '--render требует новую папку, чтобы не перезаписать файлы'
            collect_settings
            validate_settings
            if [[ -n $LIMIT ]]; then select_shaper_ports; fi
            if [[ -n $SOCKS_GATEWAY ]]; then validate_gateway "$SOCKS_GATEWAY"; fi
            if [[ -n $WARP_PROFILE ]]; then
                WORK_DIR=$(mktemp -d)
                WARP_JSON=$WORK_DIR/warp-out.json
                warp_outbound "$WARP_PROFILE" > "$WARP_JSON"
            fi
            render_all "$RENDER_DIR"
            printf 'Только конфиги, без установки: %s\n\n' "$RENDER_DIR"
            cat "$RENDER_DIR/panel-summary.md" ;;
        install|only|check|check-tcp) install_node ;;
    esac
}

if [[ ${BASH_SOURCE[0]:-$0} == "$0" ]]; then
    trap cleanup EXIT
    trap 'on_error "$LINENO"' ERR
    main "$@"
fi
# End of remna-install
