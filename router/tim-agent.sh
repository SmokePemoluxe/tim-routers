#!/bin/sh
# tim-agent — агент удалённого управления podkop для OpenWrt.
#
# Часть сервиса https://tim-services.ru/router/ · исходный код: https://github.com/SmokePemoluxe/tim-routers
# Лицензия: GPL-3.0-or-later (файл LICENSE в репозитории).
#
# Раз в INTERVAL секунд (по умолчанию 2 мин) выходит на связь с сервером:
#   - отправляет состояние роутера и каждой секции podkop (задержка через clash API sing-box);
#   - получает задачи: сменить ключ, добавить/убрать домены, готовые списки,
#     создать/удалить секцию, прислать отчёт, обновить скрипты с GitHub;
#   - выполняет их и сразу сообщает результат.
#
# Агент НЕ выполняет произвольные команды с сервера: только перечисленные задачи,
# и только с проверкой входных данных. Wi-Fi, LAN, WAN, список устройств и ключи доступны сайту, только если
# владелец разрешил это на самом роутере (tim-agent setup). Новый ключ проверяется; не заработал — возвращается старый.
#
# Установка:   sh tim-agent.sh install https://адрес-сервера  (адрес в скрипт не зашит — передаётся при установке)
# Удаление:    tim-agent uninstall
# Состояние:   tim-agent status
# Разовый выход на связь: tim-agent sync

VERSION="2.34"
NAME="tim-agent"
REPO_RAW="https://raw.githubusercontent.com/SmokePemoluxe/tim-routers"
# Открытый ключ выпусков. Закрытый не хранится ни на сайте, ни на GitHub: без него подменить скрипты нельзя.
RELEASE_KEY="RWRo7hPX8ouqnYzvta7l6A8oEe3a9iNNavutgZOc2wWe40JUzNLYuiAr"
PODKOP_INSTALLER="https://raw.githubusercontent.com/itdoginfo/podkop/refs/heads/main/install.sh"
# Зеркало разработчиков podkop (если GitHub недоступен); ставит podkop и движок podkop-engine.
# Скрипт зеркала отправляет разработчикам podkop телеметрию установки (модель, пакеты, память).
PODKOP_MIRROR="https://mirror.podkop.net/urjw/scripts/bootstrap.sh"

BIN="/usr/bin/$NAME"
INIT="/etc/init.d/$NAME"
CONF_DIR="/etc/$NAME"
CONF="$CONF_DIR/config"
RESULTS="$CONF_DIR/results"
EVENTS="$CONF_DIR/events"
RUN_DIR="/tmp/$NAME"
RO_FILE="$CONF_DIR/readonly" # есть файл — изменения с сайта не принимаем
KEYS_OFF="$CONF_DIR/nokeys" # запрет отдавать ключи из агентов 2.26-2.30, теперь это разрешение keys
SECRET_RESULTS="$RUN_DIR/results.secret" # ответ с ключами: только в памяти, до отправки
SENT_DIR="$RUN_DIR/sent"       # копии последних отправок, чтобы владелец мог их прочитать
SENT_LOG="$CONF_DIR/sent.log"  # редкие отправки: привязка, отчёты, ключи
LUCI_VIEW="/www/luci-static/resources/view/$NAME.js"
LUCI_MENU="/usr/share/luci/menu.d/luci-app-$NAME.json"
LUCI_ACL="/usr/share/rpcd/acl.d/luci-app-$NAME.json"
TEST_URL="https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204"

SERVER=""
TOKEN=""
INVITE=""
LINK=""
INTERVAL=120
QUICK_EVERY=20 # быстрая проверка подписок между выходами на связь, с
STATUS=""
TASKS_DONE=0
RESTART_FOR_UPDATE=0

log() {
	logger -t "$NAME" "$*"
	[ -t 1 ] && echo "$*"
	return 0
}

load_conf() {
	[ -f "$CONF" ] && . "$CONF"
}

save_conf() {
	mkdir -p "$CONF_DIR"
	(umask 077; printf 'SERVER="%s"\nTOKEN="%s"\nINVITE="%s"\nLINK="%s"\n' "$SERVER" "$TOKEN" "$INVITE" "$LINK" > "$CONF")
}

# ---------- JSON ----------

# Строки из stdin → JSON-массив строк (пустые строки пропускаются)
json_list() {
	tr -d '\r' | tr '\t' ' ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' |
		awk 'BEGIN { printf "[" } NF { printf "%s\"%s\"", (n++ ? "," : ""), $0 } END { printf "]" }'
}

# Одна строка → JSON-строка (переводы строк заменяются на « / »)
json_str() {
	printf '"%s"' "$(printf '%s' "$1" | tr -d '\r' | tr '\t\n' '  ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
}

json_num() {
	case "$1" in
		''|*[!0-9]*) printf 'null' ;;
		*) printf '%s' "$1" ;;
	esac
}

# ---------- Сеть ----------

# Адрес сервера в обход DNS роутера (для curl --resolve): если DNS сломан — например, podkop
# без ключа перехватил его, — спрашиваем публичные DNS напрямую. Иначе роутер пропал бы из панели
# как раз тогда, когда его нужно чинить удалённо.
server_resolve() {
	host=$(printf '%s' "$SERVER" | sed -E 's#^[a-z]+://##; s#[/:].*##')
	port=$(printf '%s' "$SERVER" | sed -nE 's#^[a-z]+://[^/:]+:([0-9]+).*#\1#p')
	if [ -z "$port" ]; then
		case "$SERVER" in https://*) port=443 ;; *) port=80 ;; esac
	fi
	for ns in 1.1.1.1 8.8.8.8 77.88.8.8; do
		ip=$(nslookup "$host" "$ns" 2>/dev/null | sed -n '/^Name/,$p' | awk '/^Address/ && $2 !~ /:/ { print $2; exit }')
		if [ -n "$ip" ]; then
			echo "$host:$port:$ip"
			return
		fi
	done
}

# curl к серверу; при ошибке «не удалось узнать адрес» (код 6) — повтор в обход DNS роутера
server_curl() {
	out=$(curl "$@")
	rc=$?
	if [ "$rc" = 6 ]; then
		r=$(server_resolve)
		if [ -n "$r" ]; then
			log "DNS роутера не работает, связываюсь с сервером через публичный DNS"
			out=$(curl --resolve "$r" "$@")
			rc=$?
		fi
	fi
	printf '%s' "$out"
	return "$rc"
}

http_post() { # $1 — действие API, $2 — файл с телом запроса
	server_curl -s -m 40 -X POST -H "X-Token: $TOKEN" -H 'Content-Type: application/json' \
		--data-binary "@$2" "$SERVER/api.php?a=$1"
}

# ---------- «Что ушло на сайт» ----------
# Копия каждой отправки остаётся на роутере, посмотреть: LuCI или «tim-agent sent».
# Код привязки и ключи в копии скрыты: это не журнал секретов, видно только, что они уходили.

sent_keep() { # вид; stdin — что отправлено
	mkdir -p "$SENT_DIR"
	(umask 077; cat > "$SENT_DIR/$1.new") && mv "$SENT_DIR/$1.new" "$SENT_DIR/$1"
}

sent_note() { # строка в журнал редких отправок
	(
		umask 077
		{ tail -n 49 "$SENT_LOG" 2>/dev/null; echo "$(date '+%Y-%m-%d %H:%M:%S') $1"; } > "$SENT_LOG.new"
	) && mv "$SENT_LOG.new" "$SENT_LOG"
}

sent_time() { # вид → когда отправлено или пусто
	[ -e "$SENT_DIR/$1" ] && date -r "$SENT_DIR/$1" '+%Y-%m-%d %H:%M:%S'
}

sent_show() { # [вид]
	case "$1" in
		sync|event|register|report)
			[ -e "$SENT_DIR/$1" ] || { echo "Такой отправки с последней перезагрузки не было"; return 0; }
			cat "$SENT_DIR/$1"
			[ "$1" = report ] || echo
			;;
		'')
			echo "Последние отправки на $SERVER (копии хранятся до перезагрузки):"
			printf '  %-9s %s\n' sync "$(sent_time sync)" event "$(sent_time event)" register "$(sent_time register)" report "$(sent_time report)"
			echo "Прочитать целиком: $NAME sent sync|event|register|report"
			echo "Привязка, отчёты и выгрузка ключей:"
			sed 's/^/  /' "$SENT_LOG" 2>/dev/null
			;;
		*) echo "Использование: $NAME sent [sync|event|register|report]"; return 1 ;;
	esac
}

clash_api_addr() {
	cfg=$(uci -q get podkop.settings.config_path)
	[ -n "$cfg" ] || cfg=/etc/sing-box/config.json
	CLASH_ADDR=$(jsonfilter -i "$cfg" -e '@.experimental.clash_api.external_controller' 2>/dev/null)
	CLASH_SECRET=$(jsonfilter -i "$cfg" -e '@.experimental.clash_api.secret' 2>/dev/null)
	case "$CLASH_ADDR" in
		0.0.0.0:*) CLASH_ADDR="127.0.0.1:${CLASH_ADDR#*:}" ;;
		:*) CLASH_ADDR="127.0.0.1$CLASH_ADDR" ;;
	esac
}

clash_get() {
	if [ -n "$CLASH_SECRET" ]; then
		curl -s -m 15 -H "Authorization: Bearer $CLASH_SECRET" "http://$CLASH_ADDR$1"
	else
		curl -s -m 15 "http://$CLASH_ADDR$1"
	fi
}

# Проверка выхода секции через sing-box. Результат: DELAY (мс) или пусто + DELAY_ERR.
section_delay() {
	DELAY=""
	DELAY_ERR=""
	if [ -z "$CLASH_ADDR" ] || ! pidof sing-box >/dev/null; then
		DELAY_ERR="podkop не запущен: возможно, в одной из секций нет ключа или ошибка в настройках"
		return
	fi
	for try in $(seq 1 "${2:-2}"); do
		resp=$(clash_get "/proxies/$1-out/delay?timeout=8000&url=$TEST_URL")
		d=$(jsonfilter -s "$resp" -e '@.delay' 2>/dev/null)
		case "$d" in
			''|*[!0-9]*|0) ;;
			*) DELAY=$d; return ;;
		esac
		[ "$try" -lt "${2:-2}" ] && sleep 3
	done
	DELAY_ERR=$(jsonfilter -s "$resp" -e '@.message' 2>/dev/null)
	[ -n "$resp" ] || DELAY_ERR="sing-box не отвечает"
	[ -n "$DELAY_ERR" ] || DELAY_ERR="нет ответа"
}

# ---------- Состояние роутера ----------

podkop_sections() {
	uci -q show podkop | sed -n 's/^podkop\.\([A-Za-z0-9_]*\)=section$/\1/p'
}

opt() {
	uci -q get "podkop.$1.$2"
}

# scheme://user@host:port/?…#name → host:port
#
# Адрес сервера из ключа, «host:port». Он уходит на сайт, поэтому только то, что точно похоже на адрес:
# у vmess:// и у старого ss://base64 на его месте стоит вся ссылка вместе с секретом
host_of() {
	ho=$(printf '%s' "$1" | sed -e 's#^[A-Za-z0-9+.-]*://##' -e 's/[?#].*//')
	case "$ho" in
		*@*) ;;
		*) case "$1" in ss://*) ho=$(b64_text "$ho") ;; esac ;;
	esac
	case "$ho" in
		*@*) ho=${ho##*@} ;;
		*) case "$1" in socks*://*) ;; *) return 0 ;; esac ;;
	esac
	printf '%s' "${ho%%/*}" | grep -xE '(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9_.-]+):[0-9][0-9,-]*|[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+' | tr -d '\n'
}

b64_text() { # base64 → текст (в сборках OpenWrt команды base64 часто нет)
	printf '%s' "$1" | tr '_-' '/+' | awk '{
		a = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
		for (i = 1; i <= length($0); i++) {
			c = index(a, substr($0, i, 1)) - 1
			if (c < 0) break
			v = v * 64 + c; n += 6
			if (n >= 8) { n -= 8; p = 2 ^ n; b = int(v / p); v -= b * p; if (b > 31 && b < 127) printf "%c", b; else exit }
		}
	}'
}

section_json() {
	s=$1
	ct=$(opt "$s" connection_type)
	pc=$(opt "$s" proxy_config_type)
	scheme=""
	host=""
	detour=""
	DELAY=""
	DELAY_ERR=""
	vif=""
	if [ "$ct" = "vpn" ]; then
		vif=$(opt "$s" interface)
		scheme=vpn
		host=$vif
		section_delay "$s"
	elif [ "$ct" = "proxy" ]; then
		case "$pc" in
			url)
				ps=$(opt "$s" proxy_string)
				scheme=${ps%%://*}
				[ "$scheme" = "vmess" ] || host=$(host_of "$ps")
				;;
			outbound)
				ob=$(opt "$s" outbound_json)
				scheme=$(jsonfilter -s "$ob" -e '@.type' 2>/dev/null)
				detour=$(jsonfilter -s "$ob" -e '@.detour' 2>/dev/null)
				detour=${detour%-out}
				;;
			*)
				scheme=$pc
				;;
		esac
		section_delay "$s"
	fi
	lt=$(opt "$s" user_domain_list_type)
	case "$lt" in
		text) domains=$(opt "$s" user_domains_text) ;;
		dynamic) domains=$(opt "$s" user_domains | tr ' ' '\n') ;;
		*) domains="" ;;
	esac
	case "$(opt "$s" user_subnet_list_type)" in
		text) subnets=$(opt "$s" user_subnets_text) ;;
		dynamic) subnets=$(opt "$s" user_subnets | tr ' ' '\n') ;;
		*) subnets="" ;;
	esac
	printf '{"name":%s,"type":%s,"config":%s,"scheme":%s,"host":%s,"interface":%s,"dr_enabled":%s,"dr_type":%s,"dr_server":%s,"detour":%s,"delay":%s,"error":%s,"list_type":%s,"subnets":%s,"devices":%s,"domains":%s,"community":%s,"remote":%s,"strict":%s,"strict_bad":%s,"exit":%s,"sub":%s}' \
		"$(json_str "$s")" "$(json_str "$ct")" "$(json_str "$pc")" "$(json_str "$scheme")" "$(json_str "$host")" \
		"$(json_str "$vif")" "$([ "$(opt "$s" domain_resolver_enabled)" = 1 ] && echo true || echo false)" \
		"$(json_str "$(opt "$s" domain_resolver_dns_type)")" "$(json_str "$(opt "$s" domain_resolver_dns_server)")" \
		"$(json_str "$detour")" "$(json_num "$DELAY")" "$(json_str "$DELAY_ERR")" "$(json_str "$lt")" \
		"$(printf '%s\n' "$subnets" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | json_list)" \
		"$(opt "$s" fully_routed_ips | tr ' ' '\n' | json_list)" \
		"$(printf '%s\n' "$domains" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | json_list)" \
		"$(opt "$s" community_lists | tr ' ' '\n' | json_list)" \
		"$(opt "$s" remote_domain_lists | tr ' ' '\n' | json_list)" \
		"$([ -f "$STRICT_DIR/$s" ] && echo true || echo false)" \
		"$([ -f "$STRICT_DIR/$s" ] && strict_bad "$s" | head -n 20 | json_list || printf '[]')" \
		"$(ip_json "$IP_DIR/$s.json")" \
		"$(sub_json "$s")"
}

sections_json() {
	clash_api_addr
	printf '['
	first=1
	for s in $(podkop_sections); do
		[ "$first" = 1 ] || printf ','
		first=0
		section_json "$s"
	done
	printf ']'
}

watchdog_json() {
	if [ -x /usr/bin/inet-watchdog ]; then
		printf '{"installed":true,"version":%s,"reboots_row":%s,"history":%s}' \
			"$(json_str "$(sed -n 's/^VERSION="\(.*\)"$/\1/p' /usr/bin/inet-watchdog | head -n 1)")" \
			"$(json_num "$(cat /etc/inet-watchdog/reboots 2>/dev/null)")" \
			"$(grep -v '^ ' /etc/inet-watchdog/history.log 2>/dev/null | tail -n 8 | json_list)"
	else
		printf '{"installed":false}'
	fi
}

# VPN-интерфейсы роутера (WireGuard, AmneziaWG, OpenVPN, tun…) — для выбора на сайте
vpn_ifaces() {
	for d in /sys/class/net/*; do
		n=${d##*/}
		case "$n" in
			wg*|awg*|tun*|tap*|ovpn*|vpn*|nordlynx*|zt*) echo "$n" ;;
			lo|br-*|eth*|lan*|wan*|phy*|wlan*|ifb*|gre*|ip6*|sit*|teql*|erspan*|bond*) ;;
			*) [ "$(cat "$d/type" 2>/dev/null)" = "65534" ] && echo "$n" ;;
		esac
	done
}

# MAC порта WAN (по нему роутер узнаётся, даже если его переустановили)
wan_mac() {
	dev=$(ubus call network.interface.wan status 2>/dev/null | jsonfilter -e '@.device' 2>/dev/null)
	[ -n "$dev" ] || dev=$(uci -q get network.wan.device)
	[ -n "$dev" ] && cat "/sys/class/net/$dev/address" 2>/dev/null
}

# Устройства в локальной сети (камеры, видеосервер): адреса владелец указывает на сайте, список приходит в каждом
# ответе. Агент только пингует их и ничего больше в локальной сети не делает.
LAN_WATCH="$CONF_DIR/lan_watch"
valid_lan_ip() { # один адрес из 10/8, 172.16/12, 192.168/16
	case "$1" in */*) return 1 ;; esac
	valid_device "$1" || return 1
	case "$1" in
		10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 0 ;;
	esac
	return 1
}

lan_watch_save() { # ответ сервера
	readonly_on && return 0
	lw_new=$(for lw_ip in $(jsonfilter -s "$1" -e '@.lan_watch[*]' 2>/dev/null | head -n 20); do
		valid_lan_ip "$lw_ip" && echo "$lw_ip"
	done)
	[ "$lw_new" = "$(cat "$LAN_WATCH" 2>/dev/null)" ] && return 0
	if [ -n "$lw_new" ]; then
		printf '%s\n' "$lw_new" > "$LAN_WATCH"
		TASKS_DONE=1 # проверить и отправить сразу, не дожидаясь следующего выхода на связь
	else
		rm -f "$LAN_WATCH"
	fi
}

lan_watch_json() {
	[ -s "$LAN_WATCH" ] || { printf '[]'; return; }
	lw_dir="$RUN_DIR/lan"
	rm -rf "$lw_dir"
	mkdir -p "$lw_dir"
	# Все разом: одно выключенное устройство не задерживает остальные
	while read -r lw_ip; do
		ping -c 3 -W 2 -q "$lw_ip" > "$lw_dir/$lw_ip" 2>/dev/null </dev/null &
	done < "$LAN_WATCH"
	wait
	lw_out=""
	while read -r lw_ip; do
		lw_out="$lw_out${lw_out:+,}{\"ip\":\"$lw_ip\",\"ms\":$(json_num "$(ping_avg < "$lw_dir/$lw_ip")"),\"dyn\":$(lan_dyn "$lw_ip")}"
	done < "$LAN_WATCH"
	rm -rf "$lw_dir"
	printf '[%s]' "$lw_out"
}

# Может ли устройство получить другой адрес: true — адрес выдан по DHCP и ни за кем не закреплён, false — закреплён,
# null — роутер его не выдавал (адрес задан на самом устройстве) или аренда уже кончилась
lan_dyn() {
	for ld_h in $(uci_sections dhcp host); do
		[ "$(uci -q get "dhcp.$ld_h.ip")" = "$1" ] && { printf false; return; }
	done
	awk -v i="$1" '$3 == i { f = 1 } END { printf "%s", (f ? "true" : "null") }' /tmp/dhcp.leases 2>/dev/null || printf null
}

ping_avg() { # вывод ping → среднее в мс, целое; пусто, если ответа не было
	sed -nE 's#.*= [0-9.]+/([0-9.]+)/.*#\1#p' | awk '{ printf "%d", $1 + 0.5 }'
}

# Пинг обычного интернета от провайдера — мимо прокси (ICMP podkop не трогает, а трафик самого роутера
# идёт мимо podkop). Для графика на сайте и приписки на плашке: видно, хорош ли сам интернет у провайдера.
wan_ping_json() {
	for wp_h in 77.88.8.8 1.1.1.1; do
		wp_out=$(ping -c 3 -W 2 -q "$wp_h" 2>/dev/null)
		wp_loss=$(printf '%s\n' "$wp_out" | sed -nE 's/.* ([0-9]+)% packet loss.*/\1/p')
		wp_avg=$(printf '%s\n' "$wp_out" | ping_avg)
		if [ -n "$wp_avg" ]; then
			printf '{"ms":%s,"loss":%s,"host":"%s"}' "$wp_avg" "${wp_loss:-0}" "$wp_h"
			return
		fi
	done
	printf '{"ms":null,"loss":100,"host":""}'
}

info_json() {
	. /etc/openwrt_release
	board=$(ubus call system board 2>/dev/null)
	sb=false
	pidof sing-box >/dev/null && sb=true
	printf '{"agent":%s,"model":%s,"openwrt":%s,"podkop":%s,"singbox":%s,"hostname":%s,"uptime":%s,"mem_free":%s,"mem_total":%s,"flash_free":%s,"tz":%s,"zone":%s,"wan":%s,"lan_ip":%s,"mac_lan":%s,"mac_wan":%s,"vpn_ifaces":%s,"singbox_running":%s,"podkop_settings":{"dns_type":%s,"dns_server":%s,"bootstrap_dns_server":%s,"dl_proxy":%s,"dl_proxy_section":%s,"update_interval":%s},' \
		"$(json_str "$VERSION")" \
		"$(json_str "$(jsonfilter -s "$board" -e '@.model' 2>/dev/null)")" \
		"$(json_str "$DISTRIB_RELEASE")" \
		"$(json_str "$(podkop show_version 2>/dev/null | head -n 1)")" \
		"$(json_str "$(sing-box version 2>/dev/null | head -n 1 | awk '{print $3}')")" \
		"$(json_str "$(uci -q get system.@system[0].hostname)")" \
		"$(json_num "$(cut -d. -f1 /proc/uptime)")" \
		"$(json_num "$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{if (t) print int(a*100/t)}' /proc/meminfo)")" \
		"$(json_num "$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)")" \
		"$(json_num "$(df -k /overlay 2>/dev/null | awk 'NR==2 {print $4}')")" \
		"$(json_str "$(date +%z)")" \
		"$(json_str "$(uci -q get system.@system[0].zonename)")" \
		"$(ip_json "$IP_DIR/wan.json")" \
		"$(json_str "$(uci -q get network.lan.ipaddr | cut -d/ -f1)")" \
		"$(json_str "$(cat /sys/class/net/br-lan/address 2>/dev/null)")" \
		"$(json_str "$(wan_mac)")" \
		"$(vpn_ifaces | json_list)" \
		"$sb" \
		"$(json_str "$(uci -q get podkop.settings.dns_type)")" \
		"$(json_str "$(uci -q get podkop.settings.dns_server)")" \
		"$(json_str "$(uci -q get podkop.settings.bootstrap_dns_server)")" \
		"$({ [ "$(uci -q get podkop.settings.download_lists_via_proxy)" = 1 ] || [ -f "$CONF_DIR/dl_auto_off" ]; } && echo true || echo false)" \
		"$(json_str "$(uci -q get podkop.settings.download_lists_via_proxy_section)")" \
		"$(json_str "$(uci -q get podkop.settings.update_interval)")"
	# Движок: podkop-engine понимает xhttp и новые REALITY-серверы (xray-core 26.9+); обычный sing-box — нет
	printf '"engine":%s,"reality_fail":%s,"sb_fatal":%s,"dl_auto_off":%s,"podkop_safe":%s,"readonly":%s,"perms":%s,"wan_ping":%s,"lan_watch":%s,"watchdog":' \
		"$(sb_engine && echo true || echo false)" \
		"$(json_num "$(logread 2>/dev/null | grep -c 'reality verification failed')")" \
		"$(json_str "$(sb_fatal)")" \
		"$([ -f "$CONF_DIR/dl_auto_off" ] && echo true || echo false)" \
		"$([ -f /tmp/inet-watchdog.podkop_safe ] && echo true || echo false)" \
		"$(readonly_on && echo true || echo false)" \
		"$(perms_json)" \
		"$(wan_ping_json)" \
		"$(lan_watch_json)"
	watchdog_json
	printf '}'
}

# ---------- Разрешения ----------
# Что сайту можно, кроме podkop. Включить разрешение можно только на самом роутере: LuCI или «tim-agent allow».
# Выключить можно и с сайта. Одно исключение: сразу после обновления, в котором разрешение появилось, роутер
# один раз принимает ответ, который владелец дал на сайте вместе с обновлением. Дальше ответ записан, и сайт
# его на «да» не поменяет.
PERMS_FILE="$CONF_DIR/perms" # строки вида wifi=1; нет строки — владельца ещё не спрашивали
PERMS="wifi net devices keys"

perm_valid() {
	case " $PERMS " in *" $1 "*) [ -n "$1" ] ;; *) return 1 ;; esac
}

perm_get() { # имя → 1, 0 или пусто
	pg_v=$(sed -n "s/^$1=\([01]\)\$/\1/p" "$PERMS_FILE" 2>/dev/null | tail -n 1)
	[ -z "$pg_v" ] && [ "$1" = keys ] && [ -f "$KEYS_OFF" ] && pg_v=0 # запрет из агентов 2.26-2.30
	echo "$pg_v"
}

perm_on() {
	[ "$(perm_get "$1")" = 1 ]
}

perm_set() { # имя 1|0
	perm_valid "$1" || return 1
	mkdir -p "$CONF_DIR" || return 1
	{ grep -v "^$1=" "$PERMS_FILE" 2>/dev/null; echo "$1=$2"; } > "$PERMS_FILE.new" && mv "$PERMS_FILE.new" "$PERMS_FILE" || return 1
	[ "$1" = keys ] && rm -f "$KEYS_OFF"
	return 0
}

perms_new() { # о чём ещё не спрашивали
	for pn in $PERMS; do [ -n "$(perm_get "$pn")" ] || echo "$pn"; done
}

perm_title() {
	case "$1" in
		wifi) echo "Wi-Fi" ;;
		net) echo "LAN и WAN" ;;
		devices) echo "устройства в сети" ;;
		keys) echo "ключи и ссылки подписок" ;;
	esac
}

perms_json() {
	pj=""
	for pp in $PERMS; do pj="$pj\"$pp\":$(perm_on "$pp" && echo true || echo false),"; done
	printf '{%s"new":%s}' "$pj" "$(perms_new | json_list)"
}

# Ответ владельца, данный на сайте вместе с обновлением. Принимается один раз и только для разрешений,
# о которых на роутере ещё не спрашивали
perms_first() { # ответ сервера
	pf_new=$(perms_new)
	[ -n "$pf_new" ] || return 0
	pf_yes=" $(jsonfilter -s "$1" -e '@.perm_first[*]' 2>/dev/null | tr '\n' ' ') "
	readonly_on && pf_yes=" "
	pf_on=""
	for pf in $pf_new; do
		case "$pf_yes" in
			*" $pf "*) perm_set "$pf" 1; pf_on="$pf_on${pf_on:+, }$(perm_title "$pf")" ;;
			*) perm_set "$pf" 0 ;;
		esac
	done
	[ -n "$pf_on" ] && sent_note "при обновлении с сайта разрешено: $pf_on"
	TASKS_DONE=1 # состояние разрешений сайт узнает сразу
}

# Вопросы в консоли: при установке и по команде «tim-agent setup»
ask_yes() { # вопрос да|нет (что выбрано по Enter)
	if [ "$2" = 1 ]; then ay_h="[Д/н]"; else ay_h="[д/Н]"; fi
	while true; do
		printf '%s %s ' "$1" "$ay_h"
		read -r ay || return 1
		case "$ay" in
			'') [ "$2" = 1 ]; return ;;
			y|Y|yes|Yes|YES|д|Д|да|Да|ДА) return 0 ;;
			n|N|no|No|NO|н|Н|нет|Нет|НЕТ) return 1 ;;
		esac
		echo "  Ответьте «да» или «нет» (можно y или n)."
	done
}

perms_ask() { # [new]: спросить только о том, о чём ещё не спрашивали
	pa_list=$PERMS
	[ "$1" = new ] && pa_list=$(perms_new)
	[ -n "$pa_list" ] || return 0
	if [ ! -t 0 ]; then
		for pa in $(perms_new); do perm_set "$pa" 0; done
		echo "Вопросы задать нельзя: нет терминала. Дополнительные разрешения выключены, включить их можно командой: tim-agent setup"
		return 0
	fi
	echo
	echo "Что разрешить сайту? Enter оставляет вариант с большой буквы."
	echo "Включить потом можно только здесь, на роутере: LuCI «Службы → Тим-роутеры» или команда tim-agent setup."
	echo "Выключить можно и с сайта."
	if [ "$1" != new ] || [ "$PERMS_FRESH" = 1 ]; then
		echo
		if ask_yes "Менять с сайта настройки podkop, обновлять скрипты и перезагружать роутер?" "$(readonly_on && echo 0 || echo 1)"; then
			readonly_on && readonly_set off
		else
			readonly_on || readonly_set on
			echo "  Включено «Только чтение»: сайт покажет состояние роутера, но ничего на нём не изменит."
		fi
	fi
	for pa in $pa_list; do
		echo
		case "$pa" in
			wifi) pa_q="Видеть и менять настройки Wi-Fi?"; echo "Wi-Fi: имя сети, канал, защита, пароль. Нынешний пароль роутер на сайт не отправляет, с сайта можно только задать новый." ;;
			net) pa_q="Видеть и менять настройки LAN и WAN?"; echo "LAN и WAN: адреса роутера, раздача адресов, тип подключения к провайдеру. Пароль PPPoE роутер на сайт не отправляет." ;;
			devices) pa_q="Показывать на сайте устройства из локальной сети?"; echo "Устройства: имена, IP- и MAC-адреса тех, кто подключён к роутеру, и закрепление адреса за устройством." ;;
			keys) pa_q="Показывать на сайте ключи по вашему запросу?"; echo "Ключи: ссылки подписок и ключи прокси. Роутер отдаёт их, только когда вы нажали «Показать ключи» и ввели пароль от кабинета." ;;
		esac
		if ask_yes "$pa_q" "$(perm_on "$pa" && echo 1 || echo 0)"; then perm_set "$pa" 1; else perm_set "$pa" 0; fi
	done
	echo
	perms_show
}

perms_show() {
	readonly_on && echo "Изменения с сайта: запрещены («Только чтение»)"
	for ps in $PERMS; do
		printf '%s: %s\n' "$(perm_title "$ps")" "$(perm_on "$ps" && echo разрешено || echo запрещено)"
	done
}

perm_cmd() { # 1|0 имена
	pc_v=$1
	shift
	[ $# -gt 0 ] || { echo "Использование: $NAME allow|deny {$(echo $PERMS | tr ' ' '|')}"; return 1; }
	for pc in "$@"; do
		perm_valid "$pc" || { echo "Нет такого разрешения: $pc. Есть: $PERMS"; return 1; }
		perm_set "$pc" "$pc_v" || return 1
		log "$(perm_title "$pc"): $([ "$pc_v" = 1 ] && echo "сайту разрешено" || echo "сайту запрещено")"
	done
}

# С сайта разрешение можно только снять
t_perm_off() {
	id=$1
	po_done=""
	for po in $(jsonfilter -s "$TASKS_RESP" -e "@.tasks[$TASK_IDX].perms[*]" 2>/dev/null); do
		perm_valid "$po" || continue
		perm_set "$po" 0
		po_done="$po_done${po_done:+, }$(perm_title "$po")"
	done
	[ -n "$po_done" ] || { add_result "$id" false "непонятно, что выключить"; return; }
	add_result "$id" true "выключено: $po_done. Включить обратно можно только на роутере"
}

# ---------- Wi-Fi, LAN, WAN и устройства ----------
# Снимок уходит на сайт, только если владелец разрешил. Паролей Wi-Fi и PPPoE в нём нет никогда.

LAN_DEV=""
lan_dev() {
	LAN_DEV=$(ubus call network.interface.lan status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)
	[ -n "$LAN_DEV" ] || LAN_DEV=br-lan
}

bool() { "$@" >/dev/null 2>&1 && printf true || printf false; }

uci_sections() { # файл тип → имена секций (у безымянных cfgXXXXXX)
	uci -X -q show "$1" | sed -n "s/^$1\.\([A-Za-z0-9_]*\)=$2\$/\1/p"
}

wifi_enc() { # значение uci → open|psk2|mixed|sae|psk|other
	case "$1" in
		''|none) echo open ;;
		sae) echo sae ;;
		sae-mixed) echo mixed ;;
		psk2|psk2+*) echo psk2 ;;
		psk|psk+*|psk-mixed*|mixed-psk*) echo psk ;;
		*) echo other ;;
	esac
}

wifi_json() {
	wj_st=$(ubus call network.wireless status 2>/dev/null)
	wj_out=""
	for wj_r in $(uci_sections wireless wifi-device); do
		wj_info=$(ubus call iwinfo info "{\"device\":\"$wj_r\"}" 2>/dev/null)
		wj_ch=$(radio_channels "$wj_r")
		wj_if=""
		for wj_i in $(uci_sections wireless wifi-iface); do
			[ "$(uci -q get "wireless.$wj_i.device")" = "$wj_r" ] || continue
			wj_n=$(jsonfilter -s "$wj_st" -e "@['$wj_r'].interfaces[@.section='$wj_i'].ifname" 2>/dev/null | head -n 1)
			wj_if="$wj_if${wj_if:+,}$(printf '{"id":%s,"mode":%s,"ssid":%s,"enc":%s,"pass":%s,"on":%s,"hidden":%s,"net":%s,"clients":%s}' \
				"$(json_str "$wj_i")" "$(json_str "$(uci -q get "wireless.$wj_i.mode")")" "$(json_str "$(uci -q get "wireless.$wj_i.ssid")")" \
				"$(json_str "$(wifi_enc "$(uci -q get "wireless.$wj_i.encryption")")")" "$(bool test -n "$(uci -q get "wireless.$wj_i.key")")" \
				"$(bool test "$(uci -q get "wireless.$wj_i.disabled")" != 1)" "$(bool test "$(uci -q get "wireless.$wj_i.hidden")" = 1)" \
				"$(json_str "$(uci -q get "wireless.$wj_i.network")")" \
				"$(json_num "$([ -n "$wj_n" ] && ubus call iwinfo assoclist "{\"device\":\"$wj_n\"}" 2>/dev/null | jsonfilter -e '@.results[*].mac' 2>/dev/null | wc -l)")")"
		done
		wj_out="$wj_out${wj_out:+,}$(printf '{"id":%s,"band":%s,"channel":%s,"now":%s,"htmode":%s,"country":%s,"on":%s,"up":%s,"channels":%s,"modes":%s,"ifaces":[%s]}' \
			"$(json_str "$wj_r")" "$(json_str "$(uci -q get "wireless.$wj_r.band")")" "$(json_str "$(uci -q get "wireless.$wj_r.channel")")" \
			"$(json_num "$(jsonfilter -s "$wj_info" -e '@.channel' 2>/dev/null)")" \
			"$(json_str "$(uci -q get "wireless.$wj_r.htmode")")" "$(json_str "$(uci -q get "wireless.$wj_r.country")")" \
			"$(bool test "$(uci -q get "wireless.$wj_r.disabled")" != 1)" "$(bool radio_up "$wj_r" "$wj_st")" \
			"$(printf '%s\n' "$wj_ch" | json_list)" "$(jsonfilter -s "$wj_info" -e '@.htmodes[*]' 2>/dev/null | json_list)" "$wj_if")"
	done
	printf '[%s]' "$wj_out"
}

radio_channels() { # радио → разрешённые каналы его диапазона (один чип может отдать каналы сразу всех)
	rc_l=$(ubus call iwinfo freqlist "{\"device\":\"$1\"}" 2>/dev/null)
	{
		jsonfilter -s "$rc_l" -e '@.results[@.restricted=false].mhz' 2>/dev/null
		echo -
		jsonfilter -s "$rc_l" -e '@.results[@.restricted=false].channel' 2>/dev/null
	} | awk -v b="$(uci -q get "wireless.$1.band")" '
		$1 == "-" { t = 1; next }
		!t { m[++n] = $1; next }
		{ f = m[++k]; x = f < 3000 ? "2g" : f < 5930 ? "5g" : f < 7200 ? "6g" : "60g"; if (b == "" || b == x) print $1 }'
}

# netifd пишет up=true, даже когда точка доступа не запустилась (неподходящая ширина, занятый радаром канал).
# Поэтому смотрим на сами интерфейсы: сеть вещает, только если интерфейс поднят
radio_up() { # радио состояние_из_ubus
	[ "$(jsonfilter -s "$2" -e "@['$1'].up" 2>/dev/null)" = true ] || return 1
	for ru_i in $(jsonfilter -s "$2" -e "@['$1'].interfaces[@.config.mode='ap'].ifname" 2>/dev/null); do
		[ "$(cat "/sys/class/net/$ru_i/operstate" 2>/dev/null)" = up ] || return 1
	done
	return 0
}

# В OpenWrt 25.12 адрес LAN записан списком «адрес/длина», раньше были отдельные ipaddr и netmask
lan_addr() {
	uci -q get network.lan.ipaddr | tr ' ' '\n' | head -n 1
}

mask_len() { # 255.255.255.0 → 24; пусто, если это не маска
	echo "$1" | awk -F. 'NF == 4 { n = 0; end = 0; for (i = 1; i <= 4; i++) { if ($i !~ /^[0-9]+$/ || $i > 255) exit; for (b = 128; b >= 1; b /= 2) { if (int($i / b) % 2) { if (end) exit; n++ } else end = 1 } } print n }'
}

len_mask() { # 24 → 255.255.255.0
	awk -v n="$1" 'BEGIN { for (i = 0; i < 4; i++) { k = n > 8 ? 8 : (n > 0 ? n : 0); printf "%s%d", (i ? "." : ""), 256 - 2 ^ (8 - k); n -= 8 } }'
}

net_json() {
	nj_a=$(lan_addr)
	case "$nj_a" in
		*/*) nj_l=${nj_a#*/}; nj_a=${nj_a%/*} ;;
		*) nj_l=$(mask_len "$(uci -q get network.lan.netmask)") ;;
	esac
	nj_w=$(ubus call network.interface.wan status 2>/dev/null)
	printf '{"lan":{"ip":%s,"len":%s,"dhcp":%s,"start":%s,"limit":%s,"lease":%s,"proto":%s},"wan":{"proto":%s,"up":%s,"ip":%s,"gw":%s,"set_ip":%s,"set_mask":%s,"set_gw":%s,"dns":%s,"own_dns":%s,"login":%s,"ppp":%s,"dev":%s}}' \
		"$(json_str "$nj_a")" "$(json_num "$nj_l")" "$(bool test "$(uci -q get dhcp.lan.ignore)" != 1)" "$(json_num "$(uci -q get dhcp.lan.start)")" \
		"$(json_num "$(uci -q get dhcp.lan.limit)")" "$(json_str "$(uci -q get dhcp.lan.leasetime)")" "$(json_str "$(uci -q get network.lan.proto)")" \
		"$(json_str "$(uci -q get network.wan.proto)")" "$(bool test "$(jsonfilter -s "$nj_w" -e '@.up' 2>/dev/null)" = true)" \
		"$(json_str "$(jsonfilter -s "$nj_w" -e '@["ipv4-address"][0].address' 2>/dev/null)")" \
		"$(json_str "$(jsonfilter -s "$nj_w" -e '@.route[@.target="0.0.0.0"].nexthop' 2>/dev/null | head -n 1)")" \
		"$(json_str "$(uci -q get network.wan.ipaddr)")" "$(json_str "$(uci -q get network.wan.netmask)")" "$(json_str "$(uci -q get network.wan.gateway)")" \
		"$(uci -q get network.wan.dns | tr ' ' '\n' | json_list)" "$(bool test "$(uci -q get network.wan.peerdns)" = 0)" \
		"$(bool test -n "$(uci -q get network.wan.username)")" "$(bool test -e /lib/netifd/proto/ppp.sh)" \
		"$(json_str "$(uci -q get network.wan.device || uci -q get network.wan.ifname)")"
}

# Кто в локальной сети: аренды DHCP, соседи по ARP, клиенты Wi-Fi. Имена от устройств чистим до букв, цифр и .-_
devices_json() {
	lan_dev
	dj="$RUN_DIR/dev"
	rm -rf "$dj"
	mkdir -p "$dj"
	dj_st=$(ubus call network.wireless status 2>/dev/null)
	for dj_n in $(jsonfilter -s "$dj_st" -e '@[*].interfaces[*].ifname' 2>/dev/null); do
		dj_f=$(ubus call iwinfo info "{\"device\":\"$dj_n\"}" 2>/dev/null | jsonfilter -e '@.frequency' 2>/dev/null)
		ubus call iwinfo assoclist "{\"device\":\"$dj_n\"}" > "$dj/a" 2>/dev/null
		jsonfilter -i "$dj/a" -e '@.results[*].mac' 2>/dev/null > "$dj/m"
		jsonfilter -i "$dj/a" -e '@.results[*].signal' 2>/dev/null > "$dj/s"
		awk -v f="${dj_f:-0}" 'NR == FNR { s[NR] = $1; next } { print "W", tolower($1), (f > 5900 ? "6" : f > 4000 ? "5" : "2.4"), s[FNR] + 0 }' "$dj/s" "$dj/m" >> "$dj/all"
	done
	# Свежесть записи ARP обновляем одним пингом: по самому пингу не судим, устройства часто на него не отвечают
	ip -4 neigh show dev "$LAN_DEV" 2>/dev/null | awk '/lladdr/ && !/REACHABLE|PERMANENT/ { print $1 }' | head -n 40 > "$dj/n"
	while read -r dj_i; do ping -c 1 -W 1 -q "$dj_i" >/dev/null 2>&1 </dev/null & done < "$dj/n"
	wait
	[ -s "$dj/n" ] && sleep 4 # ядру нужно до 5 секунд, чтобы переспросить соседа
	ip -4 neigh show dev "$LAN_DEV" 2>/dev/null | awk '/lladdr/ { for (i = 1; i < NF; i++) if ($i == "lladdr") print "N", tolower($(i + 1)), $1, $NF }' >> "$dj/all"
	awk 'NF >= 4 { print "L", tolower($2), $3, $4 }' /tmp/dhcp.leases 2>/dev/null >> "$dj/all"
	for dj_h in $(uci_sections dhcp host); do
		dj_i=$(uci -q get "dhcp.$dj_h.ip")
		for dj_m in $(uci -q get "dhcp.$dj_h.mac"); do
			echo "H $(echo "$dj_m" | tr 'A-F' 'a-f') ${dj_i:--} $(uci -q get "dhcp.$dj_h.name" | tr ' ' '_')" >> "$dj/all"
		done
	done
	awk '
		function add(m) { if (!(m in k)) { k[m] = 1; o[++n] = m } }
		function clean(x) { gsub(/[^A-Za-z0-9._-]/, "", x); return substr(x, 1, 40) }
		$2 !~ /^[0-9a-f][0-9a-f]:[0-9a-f:]+$/ || length($2) != 17 { next }
		{ if ($1 != "H") add($2) }
		$1 == "W" { w[$2] = $3; s[$2] = $4; on[$2] = 1 }
		$1 == "N" { if ($4 != "FAILED" && $4 != "INCOMPLETE") { if (!($2 in ip)) ip[$2] = $3; if ($4 == "REACHABLE" || $4 == "PERMANENT") { on[$2] = 1; ip[$2] = $3 } } }
		$1 == "L" { ip[$2] = $3; if ($4 != "*") nm[$2] = clean($4) }
		$1 == "H" { add($2); if ($3 != "-") pin[$2] = $3; if ($4 != "") nm[$2] = clean($4) }
		END {
			printf "["
			for (i = 1; i <= n && c < 100; i++) {
				m = o[i]; a = ip[m] != "" ? ip[m] : pin[m]
				if (a !~ /^[0-9.]*$/) a = ""
				printf "%s{\"mac\":\"%s\",\"ip\":\"%s\",\"name\":\"%s\",\"on\":%s,\"wifi\":\"%s\",\"signal\":%d,\"pin\":\"%s\"}", (c++ ? "," : ""), m, a, nm[m], (on[m] ? "true" : "false"), w[m], s[m], (pin[m] ~ /^[0-9.]+$/ ? pin[m] : "")
			}
			printf "]"
		}' "$dj/all" 2>/dev/null || printf '[]'
	rm -rf "$dj"
}

local_json() {
	printf '{"wifi":%s,"net":%s,"devices":%s}' \
		"$({ perm_on wifi && [ -f /etc/config/wireless ]; } && wifi_json || printf null)" \
		"$(perm_on net && net_json || printf null)" \
		"$(perm_on devices && devices_json || printf null)"
}

# ---------- Откат неудачных настроек сети ----------
# Перед изменением Wi-Fi, LAN или WAN сохраняем прежние файлы. Сайт после изменения недоступен или Wi-Fi
# не поднялся: возвращаем как было. Копия лежит во флеше: если роутер выключат посреди проверки, он вернёт
# прежние настройки при следующем запуске.
GUARD="$CONF_DIR/guard"

guard_save() { # номер_задачи файлы /etc/config
	rm -rf "$GUARD" "$GUARD.new"
	(umask 077; mkdir -p "$GUARD.new") || return 1
	echo "$1" > "$GUARD.new/id"
	shift
	for gs_f in "$@"; do
		[ -f "/etc/config/$gs_f" ] || continue
		(umask 077; cat "/etc/config/$gs_f" > "$GUARD.new/$gs_f") || return 1
	done
	mv "$GUARD.new" "$GUARD" && sync
}

guard_restore() {
	for gr_f in network wireless dhcp; do
		[ -f "$GUARD/$gr_f" ] || continue
		uci -q revert "$gr_f"
		cat "$GUARD/$gr_f" > "/etc/config/$gr_f"
	done
	net_reload "$(ls "$GUARD")"
	rm -rf "$GUARD"
	sync
}

guard_boot() { # роутер перезапустился посреди проверки
	rm -rf "$GUARD.new"
	[ -d "$GUARD" ] || return 0
	gb_id=$(cat "$GUARD/id" 2>/dev/null)
	log "прошлое изменение сети не подтверждено, возвращаю прежние настройки"
	guard_restore
	add_result "${gb_id:-0}" false "роутер перезапустился во время проверки новых настроек, поэтому вернул прежние"
}

net_reload() { # какие файлы изменены
	case "$1" in *network*) /etc/init.d/network reload >/dev/null 2>&1 ;; esac
	case "$1" in *wireless*) wifi reload >/dev/null 2>&1 ;; esac
	case "$1" in *dhcp*|*network*) /etc/init.d/dnsmasq restart >/dev/null 2>&1 ;; esac
	return 0
}

site_ok() { # сайт отвечает (любым кодом)
	[ "$(server_curl -s -o /dev/null -m 8 -w '%{http_code}' "$SERVER/api.php" 2>/dev/null)" -ge 200 ] 2>/dev/null
}

site_wait() { # сколько секунд ждать связи с сайтом
	sw_end=$(($(cut -d. -f1 /proc/uptime) + $1))
	sleep 8 # старое соединение могло ещё жить
	while [ "$(cut -d. -f1 /proc/uptime)" -lt "$sw_end" ]; do
		site_ok && return 0
		sleep 5
	done
	return 1
}

radios_wait() { # радио, которые должны работать. На каналах 5 ГГц с радаром запуск занимает больше минуты
	rw_end=$(($(cut -d. -f1 /proc/uptime) + 120))
	sleep 5
	while [ "$(cut -d. -f1 /proc/uptime)" -lt "$rw_end" ]; do
		rw_st=$(ubus call network.wireless status 2>/dev/null)
		rw_bad=""
		for rw_r in $1; do radio_up "$rw_r" "$rw_st" || rw_bad="$rw_bad $rw_r"; done
		[ -z "$rw_bad" ] && return 0
		sleep 5
	done
	return 1
}

tf_has() { # есть ли поле у задачи: у пропущенных полей настройку не трогаем
	jsonfilter -s "$TASKS_RESP" -t "@.tasks[$TASK_IDX].$1" >/dev/null 2>&1
}

has_ctl() { # есть ли в строке управляющие символы
	[ "$(printf '%s' "$1" | tr -d '\000-\037\177' | wc -c)" != "$(printf '%s' "$1" | wc -c)" ]
}

# Wi-Fi: радио (вкл., канал, ширина) и сети на нём (имя, защита, пароль, вкл., скрытая)
t_set_wifi() {
	id=$1
	sw_err=""
	sw_was=$(ubus call network.wireless status 2>/dev/null)
	uci -q revert wireless
	guard_save "$id" wireless || { add_result "$id" false "не удалось сохранить копию настроек, ничего не изменено"; return; }
	sw_k=0
	while tf_has "radios[$sw_k]"; do
		sw_p="radios[$sw_k]"
		sw_k=$((sw_k + 1))
		sw_r=$(task_field "$sw_p.id")
		case "$sw_r" in ''|*[!A-Za-z0-9_]*) sw_err="непонятное имя радио"; break ;; esac
		[ "$(uci -q get "wireless.$sw_r")" = wifi-device ] || { sw_err="на роутере нет радио $sw_r"; break; }
		if tf_has "$sw_p.on"; then
			if [ "$(task_field "$sw_p.on")" = 1 ]; then uci -q delete "wireless.$sw_r.disabled"; else uci set "wireless.$sw_r.disabled=1"; fi
		fi
		sw_info=$(ubus call iwinfo info "{\"device\":\"$sw_r\"}" 2>/dev/null)
		if tf_has "$sw_p.channel"; then
			sw_v=$(task_field "$sw_p.channel")
			sw_l=$(radio_channels "$sw_r")
			case "$sw_v" in auto) ;; ''|*[!0-9]*) sw_err="непонятный канал"; break ;; esac
			[ "$sw_v" = auto ] || [ -z "$sw_l" ] || printf '%s\n' "$sw_l" | grep -qx "$sw_v" || { sw_err="канал $sw_v это радио не поддерживает"; break; }
			uci set "wireless.$sw_r.channel=$sw_v"
		fi
		if tf_has "$sw_p.htmode"; then
			sw_v=$(task_field "$sw_p.htmode")
			sw_l=$(jsonfilter -s "$sw_info" -e '@.htmodes[*]' 2>/dev/null)
			printf '%s' "$sw_v" | grep -qE '^(HT|VHT|HE|EHT)(20|40|80|160|320)$' || { sw_err="непонятная ширина канала"; break; }
			[ -z "$sw_l" ] || printf '%s\n' "$sw_l" | grep -qx "$sw_v" || { sw_err="ширину $sw_v это радио не поддерживает"; break; }
			uci set "wireless.$sw_r.htmode=$sw_v"
		fi
	done
	sw_k=0
	while [ -z "$sw_err" ] && tf_has "ifaces[$sw_k]"; do
		sw_p="ifaces[$sw_k]"
		sw_k=$((sw_k + 1))
		sw_i=$(task_field "$sw_p.id")
		case "$sw_i" in ''|*[!A-Za-z0-9_]*) sw_err="непонятное имя сети"; break ;; esac
		[ "$(uci -q get "wireless.$sw_i")" = wifi-iface ] || { sw_err="сеть Wi-Fi на роутере уже изменилась, обновите страницу"; break; }
		[ "$(uci -q get "wireless.$sw_i.mode")" = ap ] || { sw_err="это подключение к чужому Wi-Fi, с сайта оно не меняется"; break; }
		if tf_has "$sw_p.on"; then
			if [ "$(task_field "$sw_p.on")" = 1 ]; then uci -q delete "wireless.$sw_i.disabled"; else uci set "wireless.$sw_i.disabled=1"; fi
		fi
		if tf_has "$sw_p.hidden"; then
			if [ "$(task_field "$sw_p.hidden")" = 1 ]; then uci set "wireless.$sw_i.hidden=1"; else uci -q delete "wireless.$sw_i.hidden"; fi
		fi
		if tf_has "$sw_p.ssid"; then
			sw_v=$(task_field "$sw_p.ssid")
			{ [ -z "$sw_v" ] || [ "$(printf '%s' "$sw_v" | wc -c)" -gt 32 ] || has_ctl "$sw_v"; } && { sw_err="имя сети должно занимать от 1 до 32 байт"; break; }
			uci set "wireless.$sw_i.ssid=$sw_v"
		fi
		if tf_has "$sw_p.wifi_pass"; then
			sw_v=$(task_field "$sw_p.wifi_pass")
			{ [ ${#sw_v} -lt 8 ] || [ ${#sw_v} -gt 63 ] || [ -n "$(printf '%s' "$sw_v" | tr -d ' -~')" ]; } && { sw_err="пароль Wi-Fi: от 8 до 63 латинских букв, цифр и знаков"; break; }
			uci set "wireless.$sw_i.key=$sw_v"
		fi
		if tf_has "$sw_p.enc"; then
			case "$(task_field "$sw_p.enc")" in
				open) uci set "wireless.$sw_i.encryption=none"; uci -q delete "wireless.$sw_i.key" ;;
				psk2) uci set "wireless.$sw_i.encryption=psk2" ;;
				mixed) uci set "wireless.$sw_i.encryption=sae-mixed" ;;
				sae) uci set "wireless.$sw_i.encryption=sae" ;;
				*) sw_err="непонятный вид защиты"; break ;;
			esac
			uci -q delete "wireless.$sw_i.ieee80211w" # осталось бы от прежней защиты; OpenWrt подставит нужное
		fi
		[ "$(wifi_enc "$(uci -q get "wireless.$sw_i.encryption")")" != open ] && [ -z "$(uci -q get "wireless.$sw_i.key")" ] && { sw_err="для защищённой сети нужен пароль"; break; }
	done
	sw_v=""
	if [ -n "$sw_err" ] || [ -z "$(uci -q changes wireless)" ]; then
		uci -q revert wireless
		rm -rf "$GUARD"
		add_result "$id" "$([ -z "$sw_err" ] && echo true || echo false)" "${sw_err:-на роутере уже такие настройки Wi-Fi}"
		return
	fi
	# Радио, которое молчало и до изменения, виноватым не считаем, если только его не включили сейчас
	sw_need=""
	for sw_r in $(uci_sections wireless wifi-device); do
		[ "$(uci -q get "wireless.$sw_r.disabled")" = 1 ] && continue
		sw_any=0
		for sw_i in $(uci_sections wireless wifi-iface); do
			[ "$(uci -q get "wireless.$sw_i.device")" = "$sw_r" ] && [ "$(uci -q get "wireless.$sw_i.disabled")" != 1 ] && sw_any=1
		done
		[ "$sw_any" = 1 ] || continue
		if radio_up "$sw_r" "$sw_was" || uci -q changes wireless | grep -q "^-\{0,1\}wireless\.$sw_r\.disabled"; then sw_need="$sw_need $sw_r"; fi
	done
	uci commit wireless
	log "применяю настройки Wi-Fi"
	net_reload wireless
	if ! radios_wait "$sw_need"; then
		guard_restore
		add_result "$id" false "Wi-Fi с новыми настройками не запустился ($(echo $rw_bad)), вернул прежние. Попробуйте другой канал или ширину"
		return
	fi
	if ! site_wait 60; then
		guard_restore
		add_result "$id" false "после изменения Wi-Fi пропала связь с сайтом, вернул прежние настройки"
		return
	fi
	rm -rf "$GUARD"
	add_result "$id" true "настройки Wi-Fi применены"
}

ip_num() { # 192.168.1.1 → число
	echo "$1" | awk -F. 'NF == 4 { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || length($i) > 3 || $i > 255) exit; printf "%.0f\n", ($1 * 256 + $2) * 65536 + $3 * 256 + $4 }'
}

ip_same() { # адрес адрес длина: одна ли это сеть
	awk -v a="$(ip_num "$1")" -v b="$(ip_num "$2")" -v n="$3" 'BEGIN { s = 2 ^ (32 - n); exit !(a != "" && b != "" && int(a / s) == int(b / s)) }'
}

ip_host_ok() { # адрес длина: не адрес сети и не широковещательный
	awk -v a="$(ip_num "$1")" -v n="$2" 'BEGIN { s = 2 ^ (32 - n); h = a - int(a / s) * s; exit !(a != "" && h > 0 && h < s - 1) }'
}

# LAN (адрес, маска, раздача адресов) и WAN (тип подключения)
t_set_net() {
	id=$1
	sn_err=""
	uci -q revert network
	uci -q revert dhcp
	guard_save "$id" network dhcp || { add_result "$id" false "не удалось сохранить копию настроек, ничего не изменено"; return; }
	sn_lan=0
	if tf_has lan; then
		sn_old=$(lan_addr)
		sn_ip=$(task_field lan.ip)
		sn_len=$(task_field lan.len)
		sn_wan=$(ubus call network.interface.wan status 2>/dev/null)
		sn_wip=$(jsonfilter -s "$sn_wan" -e '@["ipv4-address"][0].address' 2>/dev/null)
		sn_wl=$(jsonfilter -s "$sn_wan" -e '@["ipv4-address"][0].mask' 2>/dev/null)
		case "$sn_len" in ''|*[!0-9]*) sn_len=0 ;; esac
		if [ "$(uci -q get network.lan.proto)" != static ]; then sn_err="у LAN на роутере не постоянный адрес, такую настройку меняйте в LuCI"
		elif [ "$sn_len" -lt 16 ] || [ "$sn_len" -gt 29 ]; then sn_err="маска LAN должна быть от /16 до /29"
		elif ! valid_lan_ip "$sn_ip" || ! ip_host_ok "$sn_ip" "$sn_len"; then sn_err="адрес LAN должен быть из домашних сетей: 192.168.x.x, 10.x.x.x или 172.16-31.x.x"
		elif [ -n "$sn_wip" ] && ip_same "$sn_ip" "$sn_wip" "$(awk -v a="$sn_len" -v b="${sn_wl:-32}" 'BEGIN { print a < b ? a : b }')"; then sn_err="адрес LAN попадает в сеть провайдера ($sn_wip), интернет пропадёт. Выберите другую подсеть"
		fi
		sn_ip0=$sn_ip # ниже sn_ip и sn_len заняты под WAN
		sn_len0=$sn_len
		if [ -z "$sn_err" ]; then
			case "$sn_old" in
				*/*) sn_new="$sn_ip/$sn_len" ;;
				*) sn_new=$sn_ip ;;
			esac
			if [ "$sn_old" != "$sn_new" ]; then
				case "$sn_old" in
					*/*) uci -q delete network.lan.ipaddr; uci add_list "network.lan.ipaddr=$sn_new" ;;
					*) uci set "network.lan.ipaddr=$sn_new" ;;
				esac
				sn_lan=1
			fi
			case "$sn_old" in */*) ;; *) uci set "network.lan.netmask=$(len_mask "$sn_len")" ;; esac
			[ "$(uci -q get dhcp.lan)" = dhcp ] || { uci set dhcp.lan=dhcp; uci set dhcp.lan.interface=lan; }
			if [ "$(task_field lan.dhcp)" = 1 ]; then
				uci -q delete dhcp.lan.ignore
				sn_s=$(task_field lan.start)
				sn_l=$(task_field lan.limit)
				sn_t=$(task_field lan.lease)
				case "$sn_s$sn_l" in ''|*[!0-9]*) sn_s=0; sn_l=0 ;; esac
				if [ "${sn_s:-0}" -lt 1 ] || [ "${sn_l:-0}" -lt 1 ] || [ $((sn_s + sn_l)) -gt $(awk -v n="$sn_len" 'BEGIN { print 2 ^ (32 - n) - 1 }') ]; then
					sn_err="диапазон раздаваемых адресов не помещается в сеть /$sn_len"
				elif ! printf '%s' "$sn_t" | grep -qE '^[1-9][0-9]{0,3}[mhd]$'; then sn_err="срок аренды: например 12h"
				else
					uci set "dhcp.lan.start=$sn_s"
					uci set "dhcp.lan.limit=$sn_l"
					uci set "dhcp.lan.leasetime=$sn_t"
				fi
			else
				uci set dhcp.lan.ignore=1
			fi
		fi
	fi
	if [ -z "$sn_err" ] && tf_has wan; then
		sn_p=$(task_field wan.proto)
		case "$(uci -q get network.wan.proto)" in
			dhcp|static|pppoe) ;;
			*) sn_err="такое подключение к провайдеру с сайта не меняется, настройте его в LuCI" ;;
		esac
		if [ -z "$sn_err" ]; then
			case "$sn_p" in
				dhcp)
					for sn_o in ipaddr netmask gateway username password; do uci -q delete "network.wan.$sn_o"; done ;;
				static)
					sn_ip=$(task_field wan.ip); sn_m=$(task_field wan.mask); sn_g=$(task_field wan.gw)
					sn_len=$(mask_len "$sn_m")
					if [ -z "$sn_len" ] || [ "$sn_len" -lt 1 ] || [ "$sn_len" -gt 30 ]; then sn_err="непонятная маска WAN"
					elif ! ip_host_ok "$sn_ip" "$sn_len"; then sn_err="непонятный адрес WAN"
					elif ! ip_same "$sn_ip" "$sn_g" "$sn_len" || [ "$sn_ip" = "$sn_g" ]; then sn_err="шлюз должен быть из той же сети, что и адрес WAN"
					else
						uci set "network.wan.ipaddr=$sn_ip"; uci set "network.wan.netmask=$sn_m"; uci set "network.wan.gateway=$sn_g"
						for sn_o in username password; do uci -q delete "network.wan.$sn_o"; done
					fi ;;
				pppoe)
					if [ ! -e /lib/netifd/proto/ppp.sh ]; then sn_err="на роутере нет пакета ppp-mod-pppoe"
					else
						for sn_o in ipaddr netmask gateway; do uci -q delete "network.wan.$sn_o"; done
						for sn_o in ppp_login:username ppp_pass:password; do
							tf_has "wan.${sn_o%:*}" || continue
							sn_v=$(task_field "wan.${sn_o%:*}")
							{ [ -z "$sn_v" ] || [ ${#sn_v} -gt 128 ] || has_ctl "$sn_v"; } && { sn_err="непонятный логин или пароль PPPoE"; break; }
							uci set "network.wan.${sn_o#*:}=$sn_v"
						done
						[ -z "$sn_err" ] && { [ -z "$(uci -q get network.wan.username)" ] || [ -z "$(uci -q get network.wan.password)" ]; } && sn_err="для PPPoE нужны логин и пароль"
					fi ;;
				*) sn_err="непонятный тип подключения" ;;
			esac
		fi
		if [ -z "$sn_err" ]; then
			uci set "network.wan.proto=$sn_p"
			uci -q delete network.wan.dns
			sn_n=0
			for sn_d in $(jsonfilter -s "$TASKS_RESP" -e "@.tasks[$TASK_IDX].wan.dns[*]" 2>/dev/null | head -n 4); do
				[ -n "$(ip_num "$sn_d")" ] || { sn_err="непонятный адрес DNS"; break; }
				uci add_list "network.wan.dns=$sn_d"
				sn_n=1
			done
			if [ "$sn_n" = 1 ]; then uci set network.wan.peerdns=0; else uci -q delete network.wan.peerdns; fi
			[ "$sn_p" = static ] && [ "$sn_n" = 0 ] && sn_err="для постоянного адреса укажите DNS"
		fi
	fi
	if [ -n "$sn_err" ] || [ -z "$(uci -q changes network)$(uci -q changes dhcp)" ]; then
		uci -q revert network
		uci -q revert dhcp
		rm -rf "$GUARD"
		add_result "$id" "$([ -z "$sn_err" ] && echo true || echo false)" "${sn_err:-на роутере уже такие настройки сети}"
		return
	fi
	uci commit network
	uci commit dhcp
	log "применяю настройки сети"
	net_reload "network dhcp"
	if ! site_wait 150; then
		guard_restore
		site_wait 60
		add_result "$id" false "с новыми настройками роутер потерял связь с сайтом, вернул прежние"
		return
	fi
	rm -rf "$GUARD"
	sn_v=""
	if [ "$sn_lan" = 1 ]; then
		[ -x /etc/init.d/podkop ] && NEED_RESTART=1 # podkop слушает на адресе LAN
		sn_n=0
		for sn_h in $(uci_sections dhcp host); do
			sn_i=$(uci -q get "dhcp.$sn_h.ip")
			[ -n "$(ip_num "$sn_i")" ] && ! ip_same "$sn_i" "$sn_ip0" "$sn_len0" && sn_n=$((sn_n + 1))
		done
		sn_v=". Новый адрес роутера $sn_ip0, переподключите устройства к сети"
		[ "$sn_n" -gt 0 ] && sn_v="$sn_v. Закреплённых адресов из прежней сети: $sn_n, поменяйте их"
	fi
	add_result "$id" true "настройки сети применены$sn_v"
}

# Закрепить адрес за устройством (или снять закрепление, если адрес пуст)
t_pin_ip() {
	id=$1
	pi_m=$(task_field mac)
	pi_i=$(task_field ip)
	pi_n=$(task_field dev_name)
	printf '%s' "$pi_m" | grep -qE '^([0-9a-f]{2}:){5}[0-9a-f]{2}$' || { add_result "$id" false "непонятный MAC-адрес"; return; }
	case "$pi_n" in *[!A-Za-z0-9-]*) pi_n="" ;; esac
	pi_a=$(lan_addr)
	case "$pi_a" in */*) pi_l=${pi_a#*/}; pi_a=${pi_a%/*} ;; *) pi_l=$(mask_len "$(uci -q get network.lan.netmask)") ;; esac
	if [ -n "$pi_i" ] && { ! valid_lan_ip "$pi_i" || ! ip_host_ok "$pi_i" "${pi_l:-24}" || ! ip_same "$pi_i" "$pi_a" "${pi_l:-24}" || [ "$pi_i" = "$pi_a" ]; }; then
		add_result "$id" false "адрес $pi_i не из локальной сети роутера"
		return
	fi
	pi_s=""
	pi_o="" # другие MAC в той же записи: одно закрепление на два адаптера одного компьютера
	for pi_h in $(uci_sections dhcp host); do
		pi_hm=$(uci -q get "dhcp.$pi_h.mac" | tr 'A-F' 'a-f')
		pi_mine=0
		for pi_x in $pi_hm; do [ "$pi_x" = "$pi_m" ] && pi_mine=1; done
		if [ "$pi_mine" = 1 ]; then
			pi_s=$pi_h
			pi_o=$(for pi_x in $pi_hm; do [ "$pi_x" = "$pi_m" ] || echo "$pi_x"; done)
		elif [ -n "$pi_i" ] && [ "$(uci -q get "dhcp.$pi_h.ip")" = "$pi_i" ]; then
			add_result "$id" false "адрес $pi_i уже закреплён за другим устройством"
			return
		fi
	done
	if [ -n "$pi_i" ] && [ -n "$pi_s" ] && [ "$(uci -q get "dhcp.$pi_s.ip")" = "$pi_i" ]; then
		add_result "$id" true "адрес $pi_i уже закреплён"
		return
	fi
	if [ -n "$pi_s" ] && [ -n "$pi_o" ]; then
		# Остальные MAC остаются при своём адресе
		uci delete "dhcp.$pi_s.mac"
		for pi_x in $pi_o; do uci add_list "dhcp.$pi_s.mac=$pi_x"; done
		pi_s=""
	fi
	if [ -z "$pi_i" ]; then
		[ -n "$pi_s" ] && uci delete "dhcp.$pi_s"
	else
		[ -n "$pi_s" ] || pi_s=$(uci add dhcp host)
		uci -q delete "dhcp.$pi_s.mac"
		uci set "dhcp.$pi_s.mac=$pi_m"
		uci set "dhcp.$pi_s.ip=$pi_i"
		[ -n "$pi_n" ] && [ -z "$(uci -q get "dhcp.$pi_s.name")" ] && uci set "dhcp.$pi_s.name=$pi_n"
	fi
	uci commit dhcp
	/etc/init.d/dnsmasq reload >/dev/null 2>&1
	if [ -n "$pi_i" ]; then add_result "$id" true "адрес $pi_i закреплён"; else add_result "$id" true "адрес больше не закреплён"; fi
}

# ---------- Результаты задач ----------

# Рабочие файлы агента (среди них бывают ключи) читает только root
private_dirs() {
	mkdir -p "$RUN_DIR" "$CONF_DIR"
	chmod 700 "$RUN_DIR"
	for pd_f in "$RESULTS" "$RESULTS.sending" "$EVENTS" "$EVENTS.sending"; do
		[ -e "$pd_f" ] && chmod 600 "$pd_f"
	done
	return 0
}

add_result() { # id ok(true|false) сообщение
	mkdir -p "$CONF_DIR"
	(umask 077; printf '{"id":%s,"ok":%s,"msg":%s}\n' "$(json_num "$1")" "$2" "$(json_str "$3")" >> "$RESULTS")
	log "задача #$1: $2 · $3"
	TASKS_DONE=1
}

results_json() { # [hide] — для копии на роутере, без ключей
	{
		cat "$RESULTS.sending" 2>/dev/null
		if [ "$1" = hide ]; then
			sed 's/"secret":.*/"secret":"СКРЫТО: здесь были ключи"}/' "$SECRET_RESULTS" 2>/dev/null
		else
			cat "$SECRET_RESULTS" 2>/dev/null
		fi
	} |
		awk 'BEGIN { printf "[" } { printf "%s%s", (NR > 1 ? "," : ""), $0 } END { printf "]" }'
}

# ---------- Наблюдение за роутером ----------
# Изменения настроек НЕ через панель (кто-то зашёл в LuCI/SSH и поменял) и входы на роутер.
# Сравниваем «снимки» с прошлой проверкой. Снимок лежит на роутере и доступен только root. На сайт уходят
# имена изменённых параметров, а значения только у безобидных: списки доменов, тип подключения, пакеты.

WATCH_DIR="$CONF_DIR/watch2"
WATCH_LIST="podkop firewall network wireless dhcp system dropbear uhttpd ssh_keys root_password crontab packages"

# uci show, где каждый параметр занимает ровно одну строку: переводы строк внутри значения заменены на \001
uci_flat() {
	uci -q show "$1" | awk -v q="'" '{
		buf = open ? buf "\001" $0 : $0
		c = $0
		gsub(q "\\\\" q q, "", c) # апостроф внутри значения uci пишет как '\''
		n += gsub(q, q, c)
		open = n % 2
		if (!open) { print buf; n = 0 }
	}'
}

# Строка снимка: «=текст» показать можно, «*имя<TAB>значение» значение наружу не отдаём
watch_hidden() {
	sed 's/=/\t/; s/^/*/'
}

watch_podkop() {
	uci_flat podkop | grep -v '\.shutdown_correctly=' | awk -v q="'" '{
		p = index($0, "="); name = substr($0, 1, p - 1); v = substr($0, p + 1)
		k = split(name, part, "."); o = part[k]
		if (o ~ /^(user_domains|user_domains_text|user_subnets|user_subnets_text|community_lists|fully_routed_ips)$/) {
			# Списки: каждый домен отдельной строкой, чтобы было видно, что именно добавили
			m = split(v, line, "\001")
			for (i = 1; i <= m; i++) {
				sub(/\/\/.*/, "", line[i]); gsub(q, " ", line[i]); gsub(/,/, " ", line[i])
				c = split(line[i], w, " ")
				for (j = 1; j <= c; j++) print "=" name " " w[j]
			}
		} else if (k == 2 || o ~ /^(connection_type|proxy_config_type|interface|user_domain_list_type|user_subnet_list_type|dns_type|update_interval|download_lists_via_proxy|download_lists_via_proxy_section|domain_resolver_enabled|mixed_proxy_enabled)$/) {
			gsub(q, "", v); print "=" name "=" v
		} else print "*" name "\t" v
	}'
}

watch_dump() {
	case "$1" in
		# podkop и сторож сами меняют служебные отметки при каждом перезапуске — их не считаем
		podkop) watch_podkop ;;
		dhcp) uci_flat dhcp | grep -vE '^dhcp\.@dnsmasq\[[0-9]+\]\.(server|noresolv|cachesize|podkop_[a-z_]+|doh_[a-z_]+)=' | watch_hidden ;;
		firewall|network|wireless|system|dropbear|uhttpd) uci_flat "$1" | watch_hidden ;;
		ssh_keys) awk 'NF > 1 { print "*ключ " $1 (NF > 2 ? " " $NF : "") "\t" $0 }' /etc/dropbear/authorized_keys 2>/dev/null ;;
		root_password) printf '*пароль root\t%s\n' "$(grep '^root:' /etc/shadow 2>/dev/null | cut -d: -f2 | md5sum)" ;;
		crontab) grep -v 'podkop' /etc/crontabs/root 2>/dev/null | sed '/^[[:space:]]*$/d; s/^/*строка расписания\t/' ;;
		packages) { opkg list-installed 2>/dev/null || apk list -I 2>/dev/null; } | awk '{ print "=" $1 }' | sort ;;
	esac
}

# Строки второго снимка, которых нет в первом (grep -f с пустым файлом в busybox не находит ничего)
watch_new() { # старый новый
	awk -v o="$1" 'BEGIN { while ((getline l < o) > 0) old[l] = 1 } !($0 in old)' "$2" | watch_public | head -n 12 | json_list
}

# Строки снимка в том виде, в каком их можно показать
watch_public() {
	sed 's/^=//; s/^\*\([^\t]*\)\t.*/\1 (значение скрыто)/' | tr '\001' ' ' | awk '!seen[$0]++'
}

add_event() { # $1: JSON-строка события; $2: когда было (unix-время), по умолчанию — сейчас
	mkdir -p "$CONF_DIR"
	(umask 077; echo "${1%\}},\"ts\":${2:-$(date +%s)}}" >> "$EVENTS")
}

# $1: report — сообщить об изменениях; silent — только запомнить (после своих же задач)
watch_check() {
	mkdir -p "$WATCH_DIR" "$RUN_DIR"
	chmod 700 "$WATCH_DIR"
	rm -rf "$CONF_DIR/watch" # снимки до 2.26: в них был отпечаток паролей
	now="$RUN_DIR/w.now.$$"
	changed=""
	evs="$RUN_DIR/w.events.$$"
	: > "$evs"
	for w in $WATCH_LIST; do
		watch_dump "$w" > "$now" 2>/dev/null
		last="$WATCH_DIR/$w"
		if [ ! -f "$last" ]; then
			cp "$now" "$last"
			continue
		fi
		[ "$(md5sum < "$now")" = "$(md5sum < "$last")" ] && continue
		changed="$changed $w"
		if [ "$1" = "report" ]; then
			printf '{"type":"config","file":%s,"added":%s,"removed":%s}\n' "$(json_str "$w")" \
				"$(watch_new "$last" "$now")" \
				"$(watch_new "$now" "$last")" >> "$evs"
		fi
		cp "$now" "$last"
	done
	if [ "$1" = "report" ] && [ -n "$changed" ]; then
		log "изменено не через панель:$changed"
		if [ "$(echo $changed | wc -w)" -gt 4 ]; then
			# Сразу много разделов — похоже на сброс/переустановку: одно короткое событие, без подробностей
			add_event "$(printf '{"type":"config_mass","files":%s}' "$(echo $changed | tr ' ' '\n' | json_list)")"
		else
			while IFS= read -r e; do add_event "$e"; done < "$evs"
		fi
	fi
	rm -f "$now" "$evs"
}

# Входы в LuCI, по SSH и в веб-терминал — из системного журнала
login_check() {
	# Входы сравниваем по unix-времени из «logread -t» ([сек.мс] после даты), а дату в начале строки отрезаем:
	# она зависит от часового пояса, и после его смены все старые входы выглядели бы новыми.
	# Уже виденные входы не забываем, даже если журнал однажды прочитался пустым, —
	# иначе следующая проверка присылала бы старые входы заново, с текущим временем (ложные «входы ночью»).
	seen="$RUN_DIR/logins.seen2"
	now="$RUN_DIR/logins.now"
	{ logread -t 2>/dev/null || logread 2>/dev/null; } \
		| grep -E 'luci: (accepted|failed) login|auth succeeded for|Bad password attempt|login\[[0-9]+\]: (root login|invalid password)' \
		| sed -E 's/^[A-Za-z]{3} [A-Za-z]{3} +[0-9]+ [0-9:]{8} [0-9]{4} (\[[0-9]+\.[0-9]+\] )/\1/' > "$now"
	if [ ! -f "$seen" ] && [ "$(cut -d. -f1 /proc/uptime)" -gt 900 ]; then
		# Агент запущен (или обновлён) на давно работающем роутере — старые входы уже не новость
		cp "$now" "$seen"
		rm -f "$RUN_DIR/logins.seen"
		return
	fi
	if [ ! -s "$now" ]; then
		[ -f "$seen" ] || echo '#' > "$seen"
		return
	fi
	# Пустой список образцов в BusyBox grep -f не совпадает ни с чем — тогда новые входы терялись бы
	[ -s "$seen" ] || echo '#' > "$seen"
	grep -vxFf "$seen" "$now" | tail -n 20 | while IFS= read -r line; do
		via=""; ok=false; key=false; user=""; ip=""
		case "$line" in
			*"luci: accepted login"*) via=luci; ok=true ;;
			*"luci: failed login"*) via=luci ;;
			*"Pubkey auth succeeded"*) via=ssh; ok=true; key=true ;;
			*"auth succeeded"*) via=ssh; ok=true ;;
			*"Bad password attempt"*) via=ssh ;;
			*"root login on"*) via=terminal; ok=true; user=root ;;
			*"invalid password"*) via=terminal ;;
		esac
		[ -n "$via" ] || continue
		[ -n "$user" ] || user=$(printf '%s' "$line" | sed -nE "s/.* for '?([A-Za-z0-9_.-]+)'? .*/\1/p")
		ip=$(printf '%s' "$line" | sed -nE 's/.* from ([0-9a-fA-F.:]+[0-9a-fA-F]).*/\1/p' | sed -E 's/:[0-9]+$//')
		# Имя устройства по DHCP этого роутера (телефон, компьютер) — если адрес выдавал он
		# На какую страницу LuCI был вход: браузер (/admin/…) или приложение через API (/rpc/…)
		path=""
		[ "$via" = luci ] && path=$(printf '%s' "$line" | sed -nE 's#.* login on (/[^ ]*) for .*#\1#p' | tr -cd 'A-Za-z0-9/_.-' | cut -c1-100)
		host=""
		[ -n "$ip" ] && host=$(awk -v ip="$ip" '$3 == ip && $4 != "*" { print $4; exit }' /tmp/dhcp.leases 2>/dev/null | tr -cd 'A-Za-z0-9._-' | cut -c1-63)
		# Время самого входа (из журнала), а не время проверки
		lts=$(printf '%s' "$line" | sed -nE 's/^\[([0-9]+)\.[0-9]+\] .*/\1/p')
		add_event "$(printf '{"type":"login","via":"%s","ok":%s,"key":%s,"user":%s,"ip":%s,"host":%s,"path":%s}' "$via" "$ok" "$key" "$(json_str "$user")" "$(json_str "$ip")" "$(json_str "$host")" "$(json_str "$path")")" "$lts"
	done
	# Копим виденные входы (свежие в конце); пустой маркер «#» больше не нужен
	cat "$seen" "$now" | grep -vx '#' | sort -u | tail -n 300 > "$seen.new" && mv "$seen.new" "$seen"
}

events_json() {
	if [ -s "$EVENTS.sending" ]; then
		awk 'BEGIN { printf "[" } { printf "%s%s", (NR > 1 ? "," : ""), $0 } END { printf "]" }' "$EVENTS.sending"
	else
		printf '[]'
	fi
}

# ---------- Обмен с сервером ----------

# ---------- Подписки (ссылка, по которой провайдер отдаёт список ключей) ----------
# Роутер сам берёт свежий список, оставляет то, что умеет podkop, и кладёт в секцию режимом
# автовыбора (urltest). Ссылка хранится только здесь, на роутере.
# Для провайдера роутер — обычное приложение на телефоне с постоянным идентификатором:
# одно «устройство» в лимите подписки, без лишних отметок.
#
# В настройки podkop попадают только разрешённые сейчас серверы (sub_wanted), поэтому выбор страны
# и закрепление держатся и сразу после перезагрузки, пока агент ещё не запущен.
#
# Файлы секции в SUB_DIR:
#   .url .exclude   ссылка; слова, которые исключают сервер
#   .proto          выключенные протоколы (vless, ws, grpc, xhttp, trojan, ss, hy2) через запятую; .kinds — что есть в подписке
#   .links .names   все подходящие ключи; их адреса и названия (host:port|тип|название)
#   .stat .err      всего/подходят/когда обновлено; последняя ошибка
#   .only           разрешённые страны (слова из названий через запятую)
#   .fallback       any — если страны не отвечают, взять любые; strict — не переключать никогда
#   .fb             сейчас работаем на чужих странах (режим any, свои не отвечают)
#   .pin            закреплённый сервер: host:port|название
#   .pick           сервер, выбранный вручную «прямо сейчас» (не навсегда)
#   .policy         обновление списка: 1h, 2h, 3h, 6h, 24h, dead (только при потере связи), off (только вручную)
#   .sticky         не менять живой сервер на более быстрый (уходить с него только при отказе)
#   .slow           все серверы медленнее стольких мс — обновить список (не чаще раза в 5 мин); off — не обновлять; по умолчанию 2000
#   .switch         когда менять сервер на более быстрый: fast (на 50 мс), calm (на 200 мс, по умолчанию), rare (на 500 мс), sticky

SUB_DIR="$CONF_DIR/subs"
SUB_UA="Incy/2.1 CFNetwork/1568.100.1 Darwin/24.0.0"

sub_hwid() {
	if [ ! -s "$CONF_DIR/sub_hwid" ]; then
		mkdir -p "$CONF_DIR"
		cat /proc/sys/kernel/random/uuid | tr -d '-' | cut -c1-16 > "$CONF_DIR/sub_hwid"
	fi
	cat "$CONF_DIR/sub_hwid"
}

# Модель устройства для подписки: SM- и 5 знаков из HWID — постоянная и своя у каждого роутера
sub_model() {
	if [ ! -s "$CONF_DIR/sub_model" ]; then
		printf 'SM-%s' "$(sub_hwid | cut -c1-5 | tr a-z A-Z)" > "$CONF_DIR/sub_model"
	fi
	cat "$CONF_DIR/sub_model"
}

urldecode() {
	printf '%b' "$(printf '%s' "$1" | sed 's/+/ /g; s/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g')"
}

# Скачать список ключей по ссылке → строки «схема://…» в $2. Сначала как обычный клиент,
# затем как приложение (многие провайдеры отдают ключи только приложениям).
# Сам роутер ходит в интернет мимо прокси, а адрес подписки провайдер связи может блокировать. Поэтому:
# 1) напрямую, а если DNS роутера отдал подменный адрес (198.18.x.x) — по адресу из публичного DNS;
# 2) не удалось подключиться (именно соединение, а не ответ провайдера) — через текущий сервер секции $3
#    (маленький временный sing-box, как для замера выхода). SUB_VIA — каким путём скачалось.
SUBPX_PORT=45991
SUBPX_PID=""

sub_proxy_up() { # секция → 0, если поднят временный прокси через её текущий сервер
	pidof sing-box >/dev/null || return 1
	mem_second || return 1
	clash_api_addr
	[ -n "$CLASH_ADDR" ] || return 1
	IP_CFG=$(uci -q get podkop.settings.config_path)
	[ -n "$IP_CFG" ] || IP_CFG=/etc/sing-box/config.json
	spu_leaf=$(ip_leaf "$1-out") || return 1
	spu_o=$(ip_outbounds "$spu_leaf") || return 1
	mkdir -p "$RUN_DIR"
	printf '{"log":{"level":"panic"},"inbounds":[{"type":"mixed","tag":"sub-in","listen":"127.0.0.1","listen_port":%s}],"outbounds":[%s],"route":{"final":"%s"}}' \
		"$SUBPX_PORT" "$spu_o" "$spu_leaf" > "$RUN_DIR/subpx.json"
	sing-box run -c "$RUN_DIR/subpx.json" >/dev/null 2>&1 &
	SUBPX_PID=$!
	for spu_i in 1 2 3 4 5 6; do
		sleep 1
		kill -0 "$SUBPX_PID" 2>/dev/null || break
		netstat -ltn 2>/dev/null | grep -q "127.0.0.1:$SUBPX_PORT " && return 0
	done
	# netstat может не быть: процесс жив — пробуем
	kill -0 "$SUBPX_PID" 2>/dev/null && return 0
	sub_proxy_down
	return 1
}

sub_proxy_down() {
	[ -n "$SUBPX_PID" ] && kill "$SUBPX_PID" 2>/dev/null
	SUBPX_PID=""
	rm -f "$RUN_DIR/subpx.json"
}

# Адрес хоста подписки в обход подмены DNS роутера: «host:port:ip» для curl --resolve или пусто
sub_resolve() { # ссылка
	sr_h=$(printf '%s' "$1" | sed -E 's#^[a-z]+://##; s#[/?\#].*##; s#^.*@##; s#:[0-9]+$##')
	sr_p=$(printf '%s' "$1" | sed -nE 's#^[a-z]+://[^/?\#]*:([0-9]+)([/?\#].*)?$#\1#p')
	[ -n "$sr_p" ] || case "$1" in https://*) sr_p=443 ;; *) sr_p=80 ;; esac
	case "$sr_h" in *[!0-9.]*) ;; *) return ;; esac
	sr_ip=$(nslookup "$sr_h" 127.0.0.1 2>/dev/null | sed -n '/^Name/,$p' | awk '/^Address/ && $2 !~ /:/ { print $2; exit }')
	case "$sr_ip" in
		198.18.*|198.19.*|'') ;;
		*) return ;;
	esac
	for sr_ns in 1.1.1.1 8.8.8.8 77.88.8.8; do
		sr_ip=$(nslookup "$sr_h" "$sr_ns" 2>/dev/null | sed -n '/^Name/,$p' | awk '/^Address/ && $2 !~ /:/ { print $2; exit }')
		if [ -n "$sr_ip" ]; then
			echo "$sr_h:$sr_p:$sr_ip"
			return
		fi
	done
}

sub_fetch() { # ссылка файл [секция]
	SUB_STUB=""
	SUB_VIA=""
	url=$1
	out=$2
	sf_sec=$3
	raw="$RUN_DIR/sub.raw"
	sf_res=$(sub_resolve "$url")
	sf_conn=0
	for sf_route in direct proxy; do
		set --
		if [ "$sf_route" = direct ]; then
			[ -n "$sf_res" ] && set -- --resolve "$sf_res"
		else
			# Провайдер ответил (заглушки, страница, ошибка) — через прокси он скажет то же самое
			[ "$sf_conn" = 1 ] && [ -n "$sf_sec" ] || break
			sub_proxy_up "$sf_sec" || break
			set -- -x "socks5h://127.0.0.1:$SUBPX_PORT"
		fi
		for mode in plain app; do
			if [ "$mode" = plain ]; then
				curl -sSfL -m 30 "$@" -o "$raw" "$url" 2>/dev/null
			else
				# Провайдер показывает устройство как «ОС модель»: Android и свой код у каждого роутера,
				# чтобы роутеры различались в списке устройств подписки
				curl -sSfL -m 30 "$@" -A "$SUB_UA" -H "x-hwid: $(sub_hwid)" -H "x-device-os: Android" -H "x-ver-os: 14" \
					-H "x-device-model: $(sub_model)" -o "$raw" "$url" 2>/dev/null
			fi
			sf_rc=$?
			if [ "$sf_rc" != 0 ]; then
				# Не подключились совсем (адрес, соединение, таймаут, TLS) — повод попробовать через прокси
				case "$sf_rc" in 5|6|7|28|35|52|56) [ "$sf_route" = direct ] && sf_conn=1 ;; esac
				continue
			fi
			[ "$sf_route" = direct ] && sf_conn=0
			if grep -qi '<html' "$raw"; then
				continue
			elif grep -qE '^[a-z0-9]+://' "$raw"; then
				tr -d '\r' < "$raw" > "$out"
			elif base64 -d "$raw" 2>/dev/null | tr -d '\r' > "$out" && grep -qE '^[a-z0-9]+://' "$out"; then
				:
			else
				continue
			fi
			# Одни заглушки (0.0.0.0, порт 1) — значит, этому клиенту ключи не отдали
			if grep -E '^[a-z0-9]+://' "$out" | grep -vqE '@(0\.0\.0\.0|127\.0\.0\.1):'; then
				rm -f "$raw"
				SUB_STUB=""
				SUB_VIA=$sf_route
				[ "$sf_route" = proxy ] && sub_proxy_down
				return 0
			fi
			# В названиях заглушек провайдер пишет причину — покажем её на сайте
			SUB_STUB=$(grep -E '^[a-z0-9]+://.*#' "$out" | sed 's/.*#//' | while IFS= read -r sf_n; do urldecode "$sf_n"; echo; done | \
				grep . | tr -d '\000-\011\013-\037"\\' | head -n 4 | awk 'NR > 1 { printf " · " } { printf "%s", $0 }' | cut -c1-300)
		done
		[ "$sf_route" = proxy ] && sub_proxy_down
	done
	rm -f "$raw"
	[ "$sf_conn" = 1 ] && [ -z "$SUB_STUB" ] && SUB_VIA=unreachable
	return 1
}

# Записать настройку, только если она изменилась (флэш бережём). 0 — изменилась; пустая удаляет файл.
sub_opt_set() { # файл значение
	[ "$(cat "$1" 2>/dev/null)" = "$2" ] && return 1
	if [ -n "$2" ]; then
		printf '%s' "$2" > "$1"
	else
		rm -f "$1"
	fi
	return 0
}

# Слова с сайта: убрать всё, что могло бы быть понято как шаблон или разметка
sub_clean() {
	tr -d '\000-\037"`$\\*?[]|'"'"
}

# Есть ли в названии хотя бы одно слово из списка через запятую
words_match() { # название слова
	wm_ifs=$IFS
	IFS=','
	for wm_w in $2; do
		wm_w=$(echo "$wm_w" | sed 's/^ *//; s/ *$//')
		[ -n "$wm_w" ] || continue
		case "$1" in
			*"$wm_w"*)
				IFS=$wm_ifs
				return 0
				;;
		esac
	done
	IFS=$wm_ifs
	return 1
}

# Параметр из ссылки (до #), как его читает podkop
link_param() { # ссылка имя
	lp_q=${1%%#*}
	case "$lp_q" in
		*\?*) lp_q="?${lp_q#*\?}" ;;
		*) return ;;
	esac
	printf '%s' "$lp_q" | sed -n "s/.*[?&]$2=\([^&]*\).*/\1/p" | head -n 1
}

# Почему podkop не сможет работать с этой ссылкой (пусто — сможет). SB_XHTTP=1 — стоит podkop-engine.
link_unsupported() { # ссылка
	case "$1" in
		vless://*|trojan://*|hysteria2://*|hy2://*|ss://*) ;;
		vmess://*) echo "VMess podkop не поддерживает"; return ;;
		*) echo "тип ${1%%://*} podkop не поддерживает"; return ;;
	esac
	if printf '%s' "$1" | grep -qE '@(0\.0\.0\.0|127\.0\.0\.1):'; then
		echo "заглушка провайдера, не сервер"
		return
	fi
	valid_key "$1" || { echo "ссылка с недопустимыми символами"; return; }
	case "$1" in
		vless://*|trojan://*)
			lu_t=$(link_param "$1" type)
			case "$lu_t" in
				''|tcp|raw|ws|grpc) ;;
				xhttp|splithttp) [ "$SB_XHTTP" = 1 ] || { echo "транспорт xhttp: нужен движок podkop-engine"; return; } ;;
				*) echo "транспорт $lu_t podkop не поддерживает"; return ;;
			esac
			case "$(link_param "$1" security)" in
				''|tls|reality|none) ;;
				*) echo "шифрование $(link_param "$1" security) podkop не поддерживает"; return ;;
			esac
			;;
		ss://*)
			[ -n "$(link_param "$1" plugin)" ] && { echo "Shadowsocks с плагином podkop не поддерживает"; return; }
			;;
	esac
}

# Вид сервера для выбора протоколов на сайте: у VLESS он зависит от транспорта
link_kind() { # ссылка
	case "$1" in
		hysteria2://*|hy2://*) echo hy2 ;;
		trojan://*) echo trojan ;;
		ss://*) echo ss ;;
		vless://*)
			case "$(link_param "$1" type)" in
				ws) echo ws ;;
				grpc) echo grpc ;;
				xhttp|splithttp) echo xhttp ;;
				*) echo vless ;;
			esac
			;;
		*) echo other ;;
	esac
}

# Сколько каких серверов в списке: «vless:12,ws:3»
link_kinds() { # stdin
	while IFS= read -r lk_l; do link_kind "$lk_l"; done | sort | uniq -c | awk '$2 != "other" { printf "%s%s:%s", (n++ ? "," : ""), $2, $1 }'
}

# Вместо podkop и sing-box стоит tim-core: маленький движок для роутеров с 64 МБ памяти
tim_core() {
	sing-box version 2>/dev/null | head -n 1 | grep -q 'tim-core'
}

# Хватит ли памяти на второй движок рядом с основным (замер выхода, скачивание подписки через сервер)
mem_second() {
	if tim_core; then ms_need=9; else ms_need=30; fi
	[ "$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo)" -ge "$ms_need" ]
}

# Стоит ли движок podkop-engine (понимает xhttp и новые REALITY-серверы)
sb_engine() {
	sing-box version 2>/dev/null | grep -q 'tools.decode-link'
}

# Последняя причина падения sing-box из журнала (без цветовых кодов)
sb_fatal() {
	pidof sing-box >/dev/null && return
	logread 2>/dev/null | grep 'sing-box' | grep -F 'FATAL' | tail -n 1 | sed 's/\x1b\[[0-9;]*m//g; s/.*FATAL[^ ]* *//' | cut -c1-300
}

# Оставить ключи, которые понимает podkop/sing-box, и выкинуть серверы со словами из исключений.
# Отброшенные — в файл $SUB_SKIP строками «host:port|тип|название|причина» (для показа на сайте).
sub_filter() { # $1 — исключения через запятую, $2 — выключенные протоколы; stdin → stdout
	sb_engine && SB_XHTTP=1 || SB_XHTTP=0
	[ -n "$SUB_SKIP" ] && : > "$SUB_SKIP"
	while IFS= read -r l; do
		sf_why=$(link_unsupported "$l")
		sf_name=""
		case "$l" in *#*) sf_name=$(urldecode "${l#*#}" | tr -d '|') ;; esac
		if [ -z "$sf_why" ] && words_match "$sf_name" "$1"; then
			sf_why="исключён по названию"
		fi
		if [ -z "$sf_why" ] && [ -n "$2" ]; then
			case ",$2," in *",$(link_kind "$l"),"*) sf_why="протокол выключен в настройках секции" ;; esac
		fi
		if [ -n "$sf_why" ]; then
			[ -n "$SUB_SKIP" ] && printf '%s|%s|%s|%s\n' "$(host_of "$l")" "${l%%://*}" "$sf_name" "$sf_why" >> "$SUB_SKIP"
			continue
		fi
		printf '%s\n' "$l"
	done
}

# Порядок ключей для podkop: при запуске автовыбор сначала берёт первый сервер (через него же качаются
# списки), поэтому первым — последний сервер, который точно работал; REALITY без podkop-engine — в конец
# (новые серверы xray-core обычный sing-box не понимает).
sub_order() { # секция; stdin → stdout
	so_good=$(cat "$SUB_DIR/$1.good" 2>/dev/null)
	[ -f "$SUB_DIR/$1.fb" ] && so_good=""
	sb_engine && so_eng=1 || so_eng=0
	awk -v g="$so_good" -v eng="$so_eng" '
		{
			k = 1
			p = (g != "") ? index($0, "@" g) : 0
			if (p) { c = substr($0, p + length(g) + 1, 1); if (c == "" || c == "/" || c == "?" || c == "#") k = 0 }
			if (k && eng != 1 && $0 ~ /^vless:\/\// && $0 ~ /[?&]security=reality/) k = 2
			printf "%d\t%06d\t%s\n", k, NR, $0
		}' | sort -k1,1n -k2,2n | cut -f3-
}

# Запомнить сервер, через который секция сейчас работает (не чаще раза в час — флэш бережём)
sub_note_good() { # секция
	ng_f="$SUB_DIR/$1.good"
	if [ -f "$ng_f" ] && [ $(( $(date +%s) - $(date -r "$ng_f" +%s 2>/dev/null || echo 0) )) -lt 3600 ]; then
		return
	fi
	ng_sel=$(jsonfilter -s "$(clash_get "/proxies/$1-out")" -e '@.now' 2>/dev/null)
	if [ -z "$ng_sel" ] || [ "$ng_sel" = "$1-urltest-out" ]; then
		ng_sel=$(jsonfilter -s "$(clash_get "/proxies/$1-urltest-out")" -e '@.now' 2>/dev/null)
	fi
	[ -n "$ng_sel" ] || return
	ng_h=$(sub_members "$1" | awk -F'|' -v t="$ng_sel" '$1 == t { print $2; exit }')
	[ -n "$ng_h" ] || return
	if [ "$(cat "$ng_f" 2>/dev/null)" = "$ng_h" ]; then
		touch "$ng_f"
	else
		printf '%s' "$ng_h" > "$ng_f"
	fi
}

# Название сервера по его адресу
sub_name_of() { # секция host:port
	awk -F'|' -v h="$2" '$1 == h { print $3; exit }' "$SUB_DIR/$1.names" 2>/dev/null
}

# Какие ключи должны быть в podkop прямо сейчас → файл $2.
# 1 — менять нельзя (в SUB_NOTE причина), остаётся то, что уже настроено.
sub_wanted() { # секция файл
	sw_f="$SUB_DIR/$1"
	SUB_NOTE=""
	: > "$2"
	sw_pin=$(cat "$sw_f.pin" 2>/dev/null)
	if [ -n "$sw_pin" ]; then
		sw_h=${sw_pin%%|*}
		sw_n=${sw_pin#*|}
		sw_found=""
		while IFS= read -r sw_l; do
			[ "$(host_of "$sw_l")" = "$sw_h" ] && { sw_found=$sw_l; break; }
		done < "$sw_f.links"
		# Адрес мог смениться, а сервер остался — ищем по названию
		if [ -z "$sw_found" ] && [ -n "$sw_n" ]; then
			while IFS= read -r sw_l; do
				[ "$(urldecode "${sw_l#*#}")" = "$sw_n" ] && { sw_found=$sw_l; break; }
			done < "$sw_f.links"
		fi
		if [ -z "$sw_found" ]; then
			SUB_NOTE="закреплённого сервера «${sw_n:-$sw_h}» больше нет в подписке, оставлен прежний ключ, выберите другой сервер"
			return 1
		fi
		printf '%s\n' "$sw_found" > "$2"
		return 0
	fi
	sw_only=$(cat "$sw_f.only" 2>/dev/null)
	if [ -z "$sw_only" ]; then
		cp "$sw_f.links" "$2"
		return 0
	fi
	while IFS= read -r sw_l; do
		words_match "$(urldecode "${sw_l#*#}")" "$sw_only" && printf '%s\n' "$sw_l"
	done < "$sw_f.links" > "$2"
	if [ -s "$2" ] && [ ! -f "$sw_f.fb" ]; then
		return 0
	fi
	if [ "$(cat "$sw_f.fallback" 2>/dev/null)" = "strict" ]; then
		[ -s "$2" ] && return 0
		SUB_NOTE="в подписке нет серверов: $sw_only. Оставлены прежние, автопереход на другие страны выключен"
		return 1
	fi
	[ -s "$2" ] || SUB_NOTE="в подписке нет серверов: $sw_only. Работают все остальные"
	# Чужие страны — первыми: сразу после запуска автовыбор стоит на первом сервере, а свои сейчас молчат
	while IFS= read -r sw_l; do
		words_match "$(urldecode "${sw_l#*#}")" "$sw_only" || printf '%s
' "$sw_l"
	done < "$sw_f.links" > "$2.others"
	cat "$2" >> "$2.others"
	mv "$2.others" "$2"
	return 0
}

# Привести список в podkop к нужному. SUB_CHANGED=1, если что-то поменялось (применяет вызывающий).
# Допуск автовыбора секции по настройке «Когда менять сервер». 0 — допуск в uci изменён (нужен commit и reload)
sub_tolerance() { # секция
	st_f="$SUB_DIR/$1"
	# «Когда менять сервер»: допуск автовыбора — насколько другой сервер должен быть быстрее текущего.
	# Частые смены (по умолчанию в sing-box — от 50 мс) рвут соединения и добавляют нестабильности.
	# «Держаться за текущий» — 1000 мс: максимум, который принимает LuCI podkop (50–1000).
	case "$(cat "$st_f.switch" 2>/dev/null)" in
		fast) st_tol="" ;;
		rare) st_tol=500 ;;
		sticky) st_tol=1000 ;;
		*) st_tol=200 ;;
	esac
	[ -f "$st_f.sticky" ] && st_tol=1000
	if [ "$(uci -q get "podkop.$1.urltest_tolerance")" != "$st_tol" ]; then
		if [ -n "$st_tol" ]; then
			uci set "podkop.$1.urltest_tolerance=$st_tol"
		else
			uci -q delete "podkop.$1.urltest_tolerance"
		fi
		return 0
	fi
	return 1
}

sub_apply_list() { # секция
	sa_f="$SUB_DIR/$1"
	sa_want="$RUN_DIR/sub_$1.want"
	[ -s "$sa_f.links" ] || (umask 077; uci -q get "podkop.$1.urltest_proxy_links" | tr ' ' '\n' > "$sa_f.links")
	if sub_wanted "$1" "$sa_want"; then
		[ -f "$sa_f.pin" ] || { sub_order "$1" < "$sa_want" > "$sa_want.o" && mv "$sa_want.o" "$sa_want"; }
		sa_cur=$(uci -q get "podkop.$1.urltest_proxy_links" | tr ' ' '\n')
		# Переписываем, когда изменился состав. Только порядок — лишь пока sing-box лежит: тогда важно,
		# с какого сервера он начнёт (через него качаются списки), а перезапуск всё равно нужен.
		sa_need=0
		if [ "$(opt "$1" proxy_config_type)" != "urltest" ] || [ "$(printf '%s\n' "$sa_cur" | sort)" != "$(sort "$sa_want")" ]; then
			sa_need=1
		elif ! pidof sing-box >/dev/null && [ "$(printf '%s\n' "$sa_cur" | head -n 1)" != "$(head -n 1 "$sa_want")" ]; then
			sa_need=1
		fi
		if [ "$sa_need" = 1 ]; then
			uci set "podkop.$1.proxy_config_type=urltest"
			uci -q delete "podkop.$1.urltest_proxy_links"
			while IFS= read -r sa_l; do
				uci add_list "podkop.$1.urltest_proxy_links=$sa_l"
			done < "$sa_want"
			uci -q delete "podkop.$1.proxy_string"
			uci -q delete "podkop.$1.outbound_json"
			SUB_CHANGED=1
			# Выбранного вручную сервера могло не остаться в списке
			sa_pick=$(cat "$sa_f.pick" 2>/dev/null)
			if [ -n "$sa_pick" ] && ! awk -v h="$sa_pick" 'index($0, "@" h) { f = 1 } END { exit !f }' "$sa_want"; then
				sub_drop_pick "$1"
			fi
		fi
	fi
	sub_tolerance "$1" && SUB_CHANGED=1
	[ -n "$SUB_NOTE" ] && echo "$SUB_NOTE" > "$sa_f.err"
	rm -f "$sa_want"
}

# Обновить секцию из её подписки. 0 — ок (SUB_CHANGED=1, если список ключей поменялся); 1 — ошибка (SUB_ERR)
sub_refresh() { # секция
	s=$1
	f="$SUB_DIR/$s"
	SUB_ERR=""
	[ -s "$f.url" ] || { SUB_ERR="подписка не задана"; return 1; }
	mkdir -p "$RUN_DIR"
	date +%s > "$RUN_DIR/sub_$s.ts"
	if ! sub_fetch "$(cat "$f.url")" "$RUN_DIR/sub_$s.all" "$s"; then
		if [ -n "$SUB_STUB" ]; then
			SUB_ERR="провайдер не отдал серверы, его ответ: «$SUB_STUB»"
		elif [ "$SUB_VIA" = unreachable ]; then
			SUB_ERR="не удаётся подключиться к адресу подписки ни напрямую (похоже, его блокирует провайдер интернета), ни через рабочий сервер секции. Работают серверы, скачанные раньше"
		else
			SUB_ERR="подписка не отдала ключи: закончилась оплата, занят лимит устройств или ссылка неверна"
		fi
		echo "$SUB_ERR" > "$f.err"
		return 1
	fi
	SUB_SKIP="$RUN_DIR/sub_$s.skip"
	grep -E '^[a-z0-9]+://' "$RUN_DIR/sub_$s.all" | sub_filter "$(cat "$f.exclude" 2>/dev/null)" "$(cat "$f.proto" 2>/dev/null)" > "$RUN_DIR/sub_$s.use"
	SUB_SKIP=""
	sub_opt_set "$f.kinds" "$(grep -E '^[a-z0-9]+://' "$RUN_DIR/sub_$s.all" | link_kinds)"
	total=$(grep -cE '^[a-z0-9]+://' "$RUN_DIR/sub_$s.all")
	usable=$(grep -c . "$RUN_DIR/sub_$s.use")
	# Какие серверы не взяты и почему — на сайт (без ключей)
	if [ "$(cat "$f.skipped" 2>/dev/null)" != "$(cat "$RUN_DIR/sub_$s.skip" 2>/dev/null)" ]; then
		if [ -s "$RUN_DIR/sub_$s.skip" ]; then cp "$RUN_DIR/sub_$s.skip" "$f.skipped"; else rm -f "$f.skipped"; fi
	fi
	rm -f "$RUN_DIR/sub_$s.skip"
	# Что изменилось в подписке — для ответа на кнопку «Обновить» и журнала
	set -- $( {
		cut -d'|' -f1 "$f.names" 2>/dev/null | sed 's/^/o /'
		while IFS= read -r l; do printf 'n %s\n' "$(host_of "$l")"; done < "$RUN_DIR/sub_$s.use"
	} | awk '$1 == "o" { o[$2] = 1 } $1 == "n" { n[$2] = 1 } END { for (h in n) if (!(h in o)) a++; for (h in o) if (!(h in n)) r++; printf "%d %d", a + 0, r + 0 }')
	SUB_ADDED=${1:-0}
	SUB_GONE=${2:-0}
	if [ "$usable" -eq 0 ]; then
		SUB_ERR="в подписке нет серверов, которые подходят для podkop (из $total)"
		[ -s "$f.proto" ] && SUB_ERR="$SUB_ERR. Часть протоколов выключена в настройках секции, попробуйте включить их"
		echo "$SUB_ERR" > "$f.err"
		rm -f "$RUN_DIR/sub_$s.all" "$RUN_DIR/sub_$s.use"
		return 1
	fi
	rm -f "$f.err"
	echo "$total $usable $(date +%s)" > "$f.stat"
	# Флэш бережём: файлы переписываем, только если список действительно изменился
	if [ "$(cat "$f.links" 2>/dev/null)" != "$(cat "$RUN_DIR/sub_$s.use")" ]; then
		(umask 077; cp "$RUN_DIR/sub_$s.use" "$f.links")
		sub_names_write "$s"
	fi
	sub_apply_list "$s"
	rm -f "$RUN_DIR/sub_$s.all" "$RUN_DIR/sub_$s.use"
	return 0
}

# Названия серверов (без ключей) — для показа в панели
sub_names_write() { # секция
	while IFS= read -r l; do
		printf '%s|%s|%s\n' "$(host_of "$l")" "${l%%://*}" "$(urldecode "${l#*#}" | tr -d '|')"
	done < "$SUB_DIR/$1.links" > "$SUB_DIR/$1.names"
}

# До 2.27 на месте адреса у vmess:// и старого ss:// оказывалась вся ссылка. Чистим то, что осталось в файлах
sub_names_fix() {
	for nf_f in "$SUB_DIR"/*.names "$SUB_DIR"/*.skipped; do
		[ -s "$nf_f" ] || continue
		awk -F'|' '$1 != "" && $1 !~ /^(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9_.-]+):[0-9][0-9,-]*$/ && $1 !~ /^[A-Za-z0-9_-]+([.][A-Za-z0-9_-]+)+$/ { f = 1 } END { exit !f }' "$nf_f" || continue
		nf_s=${nf_f##*/}
		case "$nf_f" in
			*.names) nf_s=${nf_s%.names}; [ -s "$SUB_DIR/$nf_s.links" ] && sub_names_write "$nf_s" ;;
			*) rm -f "$nf_f" ;; # список отброшенных появится снова при обновлении подписки
		esac
	done
}

# Серверы группы из настроек sing-box: строки «тег|host:port»
sub_members() { # секция
	sm_cfg=$(uci -q get podkop.settings.config_path)
	[ -n "$sm_cfg" ] || sm_cfg=/etc/sing-box/config.json
	for sm_m in $(jsonfilter -i "$sm_cfg" -e "@.outbounds[@.tag=\"$1-urltest-out\"].outbounds[*]" 2>/dev/null); do
		printf '%s|%s:%s\n' "$sm_m" \
			"$(jsonfilter -i "$sm_cfg" -e "@.outbounds[@.tag=\"$sm_m\"].server" 2>/dev/null)" \
			"$(jsonfilter -i "$sm_cfg" -e "@.outbounds[@.tag=\"$sm_m\"].server_port" 2>/dev/null)"
	done
}

# Отвечает ли хотя бы один сервер группы; $2 — проверять только серверы с этими словами в названии
# Все серверы группы отвечают медленнее порога (или не отвечают). SLOW_BEST — лучший ответ, мс (пусто — никто)
sub_all_slow() { # секция порог_мс
	SLOW_BEST=""
	as_g=$(clash_get "/group/$1-urltest-out/delay?timeout=8000&url=$TEST_URL")
	case "$as_g" in
		\{*) ;;
		*) return 1 ;; # не смогли проверить — не трогаем
	esac
	SLOW_BEST=$(printf '%s' "$as_g" | tr ',{}' '\n\n\n' | sed -nE 's/.*:[[:space:]]*([0-9]+)[[:space:]]*$/\1/p' | sort -n | head -n 1)
	[ -z "$SLOW_BEST" ] || [ "$SLOW_BEST" -gt "$2" ]
}

sub_any_alive() { # секция [слова]
	aa_tmp="$RUN_DIR/sub_$1.members"
	aa_rc=1
	sub_members "$1" > "$aa_tmp"
	# Все серверы группы разом (параллельно, ~5 с); в ответе только ответившие. Не вышло — по одному, как раньше.
	aa_g=$(clash_get "/group/$1-urltest-out/delay?timeout=5000&url=$TEST_URL")
	case "$aa_g" in
		\{*) aa_par=1 ;;
		*) aa_par=0 ;;
	esac
	while IFS='|' read -r aa_tag aa_host; do
		if [ -n "$2" ] && ! words_match "$(sub_name_of "$1" "$aa_host")" "$2"; then
			continue
		fi
		if [ "$aa_par" = 1 ]; then
			aa_d=$(jsonfilter -s "$aa_g" -e "@[\"$aa_tag\"]" 2>/dev/null)
		else
			aa_d=$(jsonfilter -s "$(clash_get "/proxies/$aa_tag/delay?timeout=6000&url=$TEST_URL")" -e '@.delay' 2>/dev/null)
		fi
		case "$aa_d" in
			''|*[!0-9]*|0) ;;
			*) aa_rc=0; break ;;
		esac
	done < "$aa_tmp"
	rm -f "$aa_tmp"
	return $aa_rc
}

# Переключить группу секции на тег (без перезапуска podkop). 0 — переключено.
sub_select() { # секция тег
	if [ -n "$CLASH_SECRET" ]; then
		ss_code=$(curl -s -m 8 -o /dev/null -w '%{http_code}' -X PUT -H "Authorization: Bearer $CLASH_SECRET" -d "{\"name\":\"$2\"}" "http://$CLASH_ADDR/proxies/$1-out")
	else
		ss_code=$(curl -s -m 8 -o /dev/null -w '%{http_code}' -X PUT -d "{\"name\":\"$2\"}" "http://$CLASH_ADDR/proxies/$1-out")
	fi
	[ "$ss_code" = "204" ]
}

# Автовыбор сам перепроверяет серверы раз в 3 минуты. Если текущий умер, а другие живы, просим сделать это сейчас.
sub_nudge() { # секция
	clash_get "/group/$1-urltest-out/delay?timeout=6000&url=$TEST_URL" >/dev/null 2>&1
}

# Закрыть открытые соединения, чтобы они сразу пошли через новый сервер
sub_close_conns() {
	if [ -n "$CLASH_SECRET" ]; then
		curl -s -m 8 -o /dev/null -X DELETE -H "Authorization: Bearer $CLASH_SECRET" "http://$CLASH_ADDR/connections"
	else
		curl -s -m 8 -o /dev/null -X DELETE "http://$CLASH_ADDR/connections"
	fi
}

# Номера соединений, в цепочке которых есть хоть один из тегов. На входе — ответ /connections:
# {"connections":[{"chains":["…","…"],"download":0,"id":"…",…},…]}
conn_ids() { # теги через пробел
	sed 's/{"chains":\[/\
&/g' | awk -v tags="$1" '
		BEGIN { n = split(tags, t, " ") }
		/^\{"chains":\[/ {
			e = index($0, "]")
			c = substr($0, 1, e)
			hit = 0
			for (i = 1; i <= n; i++) if (index(c, "\"" t[i] "\"")) hit = 1
			if (!hit) next
			r = substr($0, e)
			p = index(r, "\"id\":\"")
			if (!p) next
			r = substr(r, p + 6)
			print substr(r, 1, index(r, "\"") - 1)
		}'
}

# То же, но только соединения этой секции и секций, которые ходят через неё (цепочка «секция через секцию»):
# остальные секции и прямой интернет не трогаем
sub_close_section() { # секция
	sc_cfg=$(uci -q get podkop.settings.config_path)
	sc_tags="$1-out $(jsonfilter -i "${sc_cfg:-/etc/sing-box/config.json}" -e "@.outbounds[@.detour=\"$1-out\"].tag" 2>/dev/null | tr '\n' ' ')"
	for sc_id in $(clash_get "/connections" | conn_ids "$sc_tags"); do
		case "$sc_id" in *[!A-Za-z0-9-]*) continue ;; esac
		if [ -n "$CLASH_SECRET" ]; then
			curl -s -m 5 -o /dev/null -X DELETE -H "Authorization: Bearer $CLASH_SECRET" "http://$CLASH_ADDR/connections/$sc_id"
		else
			curl -s -m 5 -o /dev/null -X DELETE "http://$CLASH_ADDR/connections/$sc_id"
		fi
	done
}

# ---------- Скачущие серверы ----------
# Бывает сервер, который отвечает на проверку быстрее всех, а через пару минут работы умирает. Автовыбор
# возвращается на него снова и снова, и интернет «моргает» по кругу. Поэтому сервер, переставший отвечать
# под нагрузкой, уходит в карантин (30 минут, при повторах 2 и 6 часов), а агент сам держит группу
# на живом сервере вне карантина — через API, без перезапуска podkop. Всё в /tmp: после перезагрузки — с нуля.
#   sub_<секция>.quar  строки «ключ|до какого времени|сколько раз|когда отказал»
#   sub_<секция>.hold  ключ сервера, который сейчас держит агент
#   sub_<секция>.susp  «ключ|когда»: сервер не ответил, но тут же ожил (мог моргнуть и сам интернет) —
#                      первый раз прощаем, второй за 10 минут — карантин
# Ключ сервера — хэш его ссылки без названия: адрес у нескольких серверов бывает общий, а номера меняются.
QUAR_FORGET=43200 # отказы старше 12 часов не считаем

# Серверы группы: «тег|ключ» (только те, что есть в работающем sing-box)
sub_keys() { # секция
	sk_cfg=$(uci -q get podkop.settings.config_path)
	jsonfilter -i "${sk_cfg:-/etc/sing-box/config.json}" -e "@.outbounds[@.tag=\"$1-urltest-out\"].outbounds[*]" 2>/dev/null > "$RUN_DIR/sub_$1.ktags"
	sk_i=0
	uci -q get "podkop.$1.urltest_proxy_links" | tr ' ' '\n' | grep . | while IFS= read -r sk_l; do
		sk_i=$((sk_i + 1))
		grep -qx "$1-$sk_i-out" "$RUN_DIR/sub_$1.ktags" || continue
		printf '%s|%s\n' "$1-$sk_i-out" "$(printf '%s' "${sk_l%%#*}" | md5sum | cut -c1-16)"
	done
	rm -f "$RUN_DIR/sub_$1.ktags"
}

# Тег сервера, через который секция работает сейчас
sub_now_tag() { # секция
	nt=$(jsonfilter -s "$(clash_get "/proxies/$1-out")" -e '@.now' 2>/dev/null)
	if [ -z "$nt" ] || [ "$nt" = "$1-urltest-out" ]; then
		nt=$(jsonfilter -s "$(clash_get "/proxies/$1-urltest-out")" -e '@.now' 2>/dev/null)
	fi
	echo "$nt"
}

# Сервер отказал под нагрузкой — в карантин
sub_quarantine() { # секция ключ
	qr_f="$RUN_DIR/sub_$1.quar"
	qr_now=$(date +%s)
	qr_n=$(awk -F'|' -v k="$2" -v t="$qr_now" -v o="$QUAR_FORGET" '$1 == k && t - $4 < o { n = $3 } END { print n + 1 }' "$qr_f" 2>/dev/null)
	[ -n "$qr_n" ] || qr_n=1
	case "$qr_n" in 1) qr_t=1800 ;; 2) qr_t=7200 ;; *) qr_t=21600 ;; esac
	awk -F'|' -v k="$2" -v t="$qr_now" -v o="$QUAR_FORGET" '$1 != k && t - $4 < o' "$qr_f" 2>/dev/null > "$qr_f.new"
	printf '%s|%s|%s|%s\n' "$2" "$((qr_now + qr_t))" "$qr_n" "$qr_now" >> "$qr_f.new"
	mv "$qr_f.new" "$qr_f"
}

# Лучший живой сервер: вне карантина — самый быстрый; все живые в карантине — отказавший раньше всех.
# $2 — тег, который не брать (текущий). Пусто — живых нет. Ответ проверки группы остаётся в sub_<секция>.grp
sub_best() { # секция [тег]
	bs_g=$(clash_get "/group/$1-urltest-out/delay?timeout=5000&url=$TEST_URL")
	printf '%s' "$bs_g" > "$RUN_DIR/sub_$1.grp"
	case "$bs_g" in \{*) ;; *) return ;; esac
	bs_now=$(date +%s)
	sub_keys "$1" | while IFS='|' read -r bs_tag bs_key; do
		[ "$bs_tag" = "$2" ] && continue
		bs_d=$(jsonfilter -s "$bs_g" -e "@[\"$bs_tag\"]" 2>/dev/null)
		case "$bs_d" in ''|*[!0-9]*|0) continue ;; esac
		bs_q=$(awk -F'|' -v k="$bs_key" -v t="$bs_now" '$1 == k && $2 > t { print $4 }' "$RUN_DIR/sub_$1.quar" 2>/dev/null)
		if [ -n "$bs_q" ]; then
			printf '1 %s %s %s\n' "$bs_q" "$bs_tag" "$bs_key"
		else
			printf '0 %s %s %s\n' "$bs_d" "$bs_tag" "$bs_key"
		fi
	done | sort -k1,1n -k2,2n | head -n 1 | cut -d' ' -f3,4
}

# Текущий сервер отказал, но живые есть: отказавшего — в карантин, группу — на лучший живой. 1 — не вышло
sub_failover() { # секция
	fo_tag=$(sub_now_tag "$1")
	fo_key=$(sub_keys "$1" | awk -F'|' -v t="$fo_tag" '$1 == t && !f++ { print $2 }')
	set -- "$1" $(sub_best "$1" "$fo_tag")
	[ -n "$3" ] || return 1
	fo_d=$(jsonfilter -i "$RUN_DIR/sub_$1.grp" -e "@[\"$fo_tag\"]" 2>/dev/null)
	rm -f "$RUN_DIR/sub_$1.grp"
	case "$fo_d" in
		''|*[!0-9]*|0) ;;
		*)
			if ! awk -F'|' -v k="$fo_key" -v t="$(date +%s)" '$1 == k && t - $2 < 600 { f = 1 } END { exit !f }' "$RUN_DIR/sub_$1.susp" 2>/dev/null; then
				printf '%s|%s\n' "$fo_key" "$(date +%s)" > "$RUN_DIR/sub_$1.susp"
				sub_close_section "$1"
				return 0
			fi
			;;
	esac
	rm -f "$RUN_DIR/sub_$1.susp"
	sub_select "$1" "$2" || return 1
	printf '%s' "$3" > "$RUN_DIR/sub_$1.hold"
	[ -n "$fo_key" ] && sub_quarantine "$1" "$fo_key"
	sub_close_section "$1"
	log "подписка $1: сервер $fo_tag перестал отвечать, отправлен в карантин, перешёл на $2"
	return 0
}

# Пока есть карантин, держим выбранный агентом сервер (sing-box после перезапуска вернулся бы к автовыбору);
# карантин кончился — возвращаем обычный автовыбор.
sub_hold_keep() { # секция
	hk_f="$RUN_DIR/sub_$1.hold"
	[ -f "$hk_f" ] || return 0
	if ! awk -F'|' -v t="$(date +%s)" '$2 > t { f = 1 } END { exit !f }' "$RUN_DIR/sub_$1.quar" 2>/dev/null; then
		# «Держаться за сервер»: живой сервер не меняем, остаёмся на нём
		[ -f "$SUB_DIR/$1.sticky" ] && return 0
		rm -f "$hk_f"
		sub_select "$1" "$1-urltest-out"
		return 0
	fi
	hk_tag=$(sub_keys "$1" | awk -F'|' -v k="$(cat "$hk_f")" '$2 == k && !f++ { print $1 }')
	if [ -z "$hk_tag" ]; then
		# Этого сервера больше нет в списке: снова выбрать лучший вне карантина
		set -- "$1" $(sub_best "$1")
		rm -f "$RUN_DIR/sub_$1.hold"
		if [ -n "$3" ] && sub_select "$1" "$2"; then printf '%s' "$3" > "$RUN_DIR/sub_$1.hold"; else sub_select "$1" "$1-urltest-out"; fi
	elif [ "$(jsonfilter -s "$(clash_get "/proxies/$1-out")" -e '@.now' 2>/dev/null)" != "$hk_tag" ]; then
		sub_select "$1" "$hk_tag"
	fi
}

# Забыть ручной выбор. Если sing-box запомнил его номер, вернуть автовыбор при следующей проверке.
sub_drop_pick() { # секция
	rm -f "$SUB_DIR/$1.pick"
	: > "$RUN_DIR/sub_$1.reselect"
}

sub_inet_ok() {
	for sio_ip in 1.1.1.1 8.8.8.8 77.88.8.8; do
		ping -c 1 -W 3 "$sio_ip" >/dev/null 2>&1 && return 0
	done
	return 1
}

sub_note_event() { # секция текст
	log "подписка $1: $2"
	add_event "$(printf '{"type":"sub_note","section":%s,"text":%s}' "$(json_str "$1")" "$(json_str "$2")")"
}

# Как часто обновлять список по времени (0 — по времени не обновлять)
sub_every() { # секция
	case "$(cat "$SUB_DIR/$1.policy" 2>/dev/null)" in
		1h) echo 3600 ;;
		2h) echo 7200 ;;
		3h) echo 10800 ;;
		24h) echo 86400 ;;
		dead|off) echo 0 ;;
		*) echo 21600 ;;
	esac
}

# Одна секция за один проход. SUB_CHANGED=1, если список в podkop поменялся.
sub_tick_one() { # секция
	t_s=$1
	t_f="$SUB_DIR/$t_s"
	t_only=$(cat "$t_f.only" 2>/dev/null)
	t_pin=$(cat "$t_f.pin" 2>/dev/null)
	t_policy=$(cat "$t_f.policy" 2>/dev/null)
	t_last=$(cat "$RUN_DIR/sub_$t_s.ts" 2>/dev/null)
	t_upd=$(cut -d' ' -f3 "$t_f.stat" 2>/dev/null)
	[ "${t_upd:-0}" -gt "${t_last:-0}" ] 2>/dev/null && t_last=$t_upd
	t_age=$((t_now - ${t_last:-0}))
	t_every=$(sub_every "$t_s")
	t_fetch=0
	[ "$t_every" -gt 0 ] && [ "$t_age" -ge "$t_every" ] && t_fetch=1

	if ! pidof sing-box >/dev/null; then
		# podkop не работает: свежий список мог бы помочь (но не чаще раза в 10 минут)
		[ "$t_policy" != "off" ] && [ "$t_age" -ge 600 ] && t_fetch=1
		# Без скачивания: поставить первым последний рабочий сервер (с него sing-box начнёт и скачает списки)
		if [ "$t_fetch" = 0 ] && [ -s "$t_f.links" ]; then
			SUB_CHANGED=0
			sub_apply_list "$t_s"
			t_reorder=$SUB_CHANGED
		fi
	else
		# Вернуть автовыбор после снятого ручного выбора
		if [ -f "$RUN_DIR/sub_$t_s.reselect" ]; then
			[ -f "$t_f.pick" ] || sub_select "$t_s" "$t_s-urltest-out"
			rm -f "$RUN_DIR/sub_$t_s.reselect"
		fi
		# Ручной выбор держим, в том числе после перезапуска sing-box
		t_pick=$(cat "$t_f.pick" 2>/dev/null)
		if [ -n "$t_pick" ]; then
			t_tag=$(sub_members "$t_s" | awk -F'|' -v h="$t_pick" '$2 == h { print $1; exit }')
			if [ -z "$t_tag" ]; then
				sub_drop_pick "$t_s"
				t_pick=""
			elif [ "$(jsonfilter -s "$(clash_get "/proxies/$t_s-out")" -e '@.now' 2>/dev/null)" != "$t_tag" ]; then
				sub_select "$t_s" "$t_tag"
			fi
		fi

		# Закреплённый или выбранный вручную сервер агент не подменяет
		if [ -z "$t_pick" ] && [ -z "$t_pin" ]; then
			sub_hold_keep "$t_s"
		else
			rm -f "$RUN_DIR/sub_$t_s.hold"
		fi

		# Две попытки: один потерянный ответ — ещё не отказ сервера
		section_delay "$t_s" 2
		if [ -n "$DELAY" ]; then
			rm -f "$RUN_DIR/sub_$t_s.fails"
			sub_note_good "$t_s"
			# Работает, но медленно: если медленные ВСЕ серверы — свежий список подписки может помочь.
			# Проверяем группу, только когда медленный уже текущий; скачиваем не чаще раза в 5 минут.
			t_slow=$(cat "$t_f.slow" 2>/dev/null || echo 2000)
			if [ "$t_slow" != off ] && [ "$DELAY" -gt "$t_slow" ] 2>/dev/null && [ "$t_policy" != off ] && [ "$t_age" -ge 300 ] && \
				[ -z "$t_pin" ] && sub_all_slow "$t_s" "$t_slow"; then
				t_fetch=1
				sub_note_event "$t_s" "все серверы отвечают медленнее $t_slow мс (лучший: ${SLOW_BEST:-нет ответа}${SLOW_BEST:+ мс}), обновляю список серверов"
			fi
		elif [ -n "$t_pick" ]; then
			# Выбранный вручную сервер умер: «навсегда» — это закрепление, а здесь возвращаем автовыбор
			rm -f "$t_f.pick"
			sub_select "$t_s" "$t_s-urltest-out"
			sub_note_event "$t_s" "выбранный вручную сервер «$(sub_name_of "$t_s" "$t_pick")» перестал отвечать, вернулся автовыбор"
		elif [ -z "$t_pin" ] && sub_failover "$t_s"; then
			# Текущий сервер молчит, другие живы: перешли на лучший живой, отказавший — в карантине
			rm -f "$RUN_DIR/sub_$t_s.fails"
		elif sub_any_alive "$t_s"; then
			# Перейти самим не вышло (нет другого живого, старый sing-box) — просим автовыбор перепроверить группу
			sub_nudge "$t_s"
			sub_close_section "$t_s"
			rm -f "$RUN_DIR/sub_$t_s.fails"
		else
			t_fails=$(( $(cat "$RUN_DIR/sub_$t_s.fails" 2>/dev/null || echo 0) + 1 ))
			echo "$t_fails" > "$RUN_DIR/sub_$t_s.fails"
			# Две проверки подряд (быстрые проверки идут раз в 20 с) и интернет есть: дело в серверах, а не в связи
			if [ "$t_fails" -ge 2 ] && sub_inet_ok; then
				[ "$t_policy" != "off" ] && [ "$t_age" -ge 300 ] && t_fetch=1
				t_tofb=1
			fi
		fi
	fi

	t_changed=0
	if [ "$t_fetch" = 1 ]; then
		SUB_CHANGED=0
		if sub_refresh "$t_s"; then
			log "подписка $t_s обновлена"
		else
			log "подписка $t_s: $SUB_ERR"
		fi
		t_changed=$SUB_CHANGED
	fi
	[ "${t_reorder:-0}" = 1 ] && t_changed=1
	t_reorder=0

	# Свои страны молчат: берём любые другие. Если список только что обновился — сначала даём шанс ему.
	if [ "${t_tofb:-0}" = 1 ] && [ "$t_changed" = 0 ] && [ -n "$t_only" ] && [ -z "$t_pin" ] && \
		[ ! -f "$t_f.fb" ] && [ "$(cat "$t_f.fallback" 2>/dev/null)" != "strict" ]; then
		: > "$t_f.fb"
		SUB_CHANGED=0
		sub_apply_list "$t_s"
		t_changed=$SUB_CHANGED
		rm -f "$RUN_DIR/sub_$t_s.fails" "$RUN_DIR/sub_$t_s.back"
		sub_note_event "$t_s" "ни один сервер ($t_only) не отвечает, временно работают другие страны"
	elif [ -f "$t_f.fb" ] && pidof sing-box >/dev/null; then
		# Вернуться на свои страны, как только они стабильно отвечают
		if sub_any_alive "$t_s" "$t_only"; then
			t_back=$(( $(cat "$RUN_DIR/sub_$t_s.back" 2>/dev/null || echo 0) + 1 ))
			echo "$t_back" > "$RUN_DIR/sub_$t_s.back"
			if [ "$t_back" -ge 2 ]; then
				rm -f "$t_f.fb" "$RUN_DIR/sub_$t_s.back"
				SUB_CHANGED=0
				sub_apply_list "$t_s"
				[ "$SUB_CHANGED" = 1 ] && t_changed=1
				sub_note_event "$t_s" "серверы ($t_only) снова отвечают, роутер вернулся на них"
			fi
		else
			rm -f "$RUN_DIR/sub_$t_s.back"
		fi
	fi
	t_tofb=0
	SUB_CHANGED=$t_changed
}

# Быстрая проверка между выходами на связь (раз в QUICK_EVERY секунд): отвечает ли текущий сервер каждой подписки.
# Если нет — сразу полный разбор (переключение, обновление подписки, запасные страны), не дожидаясь цикла агента.
quick_check() {
	[ -f "$SVC_OFF" ] && return 0
	[ -d "$SUB_DIR" ] || return 0
	pidof sing-box >/dev/null || return 0
	clash_api_addr
	[ -n "$CLASH_ADDR" ] || return 0
	qc_bad=""
	for u in "$SUB_DIR"/*.url; do
		[ -f "$u" ] || continue
		qc_s=$(basename "$u" .url)
		is_section "$qc_s" || continue
		[ "$(opt "$qc_s" connection_type)" = "proxy" ] || continue
		qc_d=$(jsonfilter -s "$(clash_get "/proxies/$qc_s-out/delay?timeout=5000&url=$TEST_URL")" -e '@.delay' 2>/dev/null)
		case "$qc_d" in
			''|*[!0-9]*|0) qc_bad=1 ;;
		esac
	done
	if [ -n "$qc_bad" ] && sync_lock; then
		subs_tick
		sync_unlock
	fi
}

# ---------- Здоровье sing-box ----------
# 1) Процесс есть, а API не отвечает минуту — sing-box завис: перезапускаем podkop.
# 2) sing-box падает при запуске, потому что не может скачать списки через прокси (например, первый сервер
#    группы не подключается) — временно качаем списки напрямую; через 6 часов стабильной работы возвращаем.
SB_HANG=0
SB_DOWN=0
podkop_note_event() { # текст
	log "podkop: $1"
	add_event "$(printf '{"type":"podkop_note","text":%s}' "$(json_str "$1")")"
}
DL_AUTO_OFF="$CONF_DIR/dl_auto_off"
sb_health() {
	[ -x /etc/init.d/podkop ] && /etc/init.d/podkop enabled || return 0
	if pidof sing-box >/dev/null; then
		SB_DOWN=0
		clash_api_addr
		[ -n "$CLASH_ADDR" ] || return 0
		if [ -z "$(clash_get /version)" ]; then
			SB_HANG=$((SB_HANG + 1))
			if [ "$SB_HANG" -ge 3 ]; then
				SB_HANG=0
				podkop_note_event "sing-box завис: работает, но не отвечает больше минуты. Перезапускаю podkop"
				/etc/init.d/podkop restart >/dev/null 2>&1
			fi
			return 0
		fi
		SB_HANG=0
		# Вернуть скачивание списков через прокси после 6 часов стабильной работы
		if [ -f "$DL_AUTO_OFF" ] && [ $(( $(date +%s) - $(date -r "$DL_AUTO_OFF" +%s 2>/dev/null || echo 0) )) -ge 21600 ]; then
			rm -f "$DL_AUTO_OFF"
			if dl_proxy_ok_section "$(uci -q get podkop.settings.download_lists_via_proxy_section)"; then
				uci set podkop.settings.download_lists_via_proxy=1
				uci commit podkop
				/etc/init.d/podkop reload >/dev/null 2>&1
				watch_check silent
				podkop_note_event "6 часов без сбоев, снова скачиваю списки через прокси"
			fi
		fi
		return 0
	fi
	SB_HANG=0
	SB_DOWN=$((SB_DOWN + 1))
	[ "$SB_DOWN" -ge 3 ] || return 0
	[ "$(uci -q get podkop.settings.download_lists_via_proxy)" = 1 ] || return 0
	sh_f=$(sb_fatal)
	case "$sh_f" in
		*rule-set*|*ruleset*) ;;
		*) return 0 ;;
	esac
	uci set podkop.settings.download_lists_via_proxy=0
	uci commit podkop
	date +%s > "$DL_AUTO_OFF"
	watch_check silent
	podkop_note_event "sing-box не запускается: списки не скачиваются через прокси ($(printf '%s' "$sh_f" | sed 's/.*: //' | cut -c1-80)). Временно качаю их напрямую и перезапускаю podkop"
	/etc/init.d/podkop restart >/dev/null 2>&1
	SB_DOWN=0
}

dl_proxy_ok_section() { # секция
	is_section "$1" && case "$(opt "$1" connection_type)" in proxy|vpn) return 0 ;; esac
	return 1
}

# Ожидание до следующего выхода на связь, с быстрыми проверками подписок
agent_wait() { # секунд
	aw_end=$(( $(date +%s) + $1 ))
	while :; do
		aw_left=$(( aw_end - $(date +%s) ))
		[ "$aw_left" -gt 0 ] || break
		[ "$aw_left" -gt "$QUICK_EVERY" ] && aw_left=$QUICK_EVERY
		sleep "$aw_left"
		if [ "$STATUS" = "active" ] && [ "$(date +%s)" -lt "$aw_end" ]; then
			sb_health
			quick_check
			# Автовыбор сменил сервер — выход перемерить сразу, а не через пару минут
			pidof sing-box >/dev/null && ip_tick
		fi
	done
}

# ---------- Внешние IP: провайдер и выход каждой секции ----------
# Запрос о своём IP и стране делает сам роутер (ipwho.is, по HTTPS), сайт никому IP не передаёт.
# Выход секции: собираем маленький конфиг sing-box только из её текущего сервера (и цепочки) и спрашиваем через него —
# основной sing-box держит свой кэш, поэтому `sing-box tools fetch` по полному конфигу не работает.
IP_DIR="$RUN_DIR/ip"
IP_EVERY=1800
IP_URL="https://ipwho.is/?lang=ru&fields=success,ip,country,country_code,city,connection"

ip_norm() { # ответ ipwho.is → короткий JSON или пусто
	[ "$(jsonfilter -s "$1" -e '@.success' 2>/dev/null)" = "true" ] || return 1
	in_isp=$(jsonfilter -s "$1" -e '@.connection.isp' 2>/dev/null)
	printf '{"ip":%s,"cc":%s,"country":%s,"city":%s,"isp":%s,"ts":%s}' \
		"$(json_str "$(jsonfilter -s "$1" -e '@.ip')")" "$(json_str "$(jsonfilter -s "$1" -e '@.country_code')")" \
		"$(json_str "$(jsonfilter -s "$1" -e '@.country')")" "$(json_str "$(jsonfilter -s "$1" -e '@.city')")" \
		"$(json_str "${in_isp:-$(jsonfilter -s "$1" -e '@.connection.org' 2>/dev/null)}")" "$(date +%s)"
}

# Запрос мимо podkop. Он забирает и трафик самого роутера: по поддельному адресу 198.18.x.x из своего DNS и по адресам
# из списков (ipwho.is стоит за Cloudflare). Поэтому настоящий адрес узнаём у внешнего DNS, а соединение
# привязываем к интерфейсу: таблица маршрутов podkop ведёт в lo, и на привязанное соединение не действует
ip_fetch() { # интерфейс
	for if_dns in 77.88.8.8 8.8.8.8 1.1.1.1; do
		for if_ip in $(nslookup -type=a ipwho.is "$if_dns" 2>/dev/null | awk '/^Name:/ { n = 1 } n && /^Address/ { print $NF }' | grep -E '^[0-9.]+$' | grep -vE '^198\.1[89]\.' | head -n 2); do
			if_r=$(curl -4 -s -m 10 --interface "$1" --resolve "ipwho.is:443:$if_ip" "$IP_URL" 2>/dev/null)
			[ -n "$if_r" ] && { printf '%s' "$if_r"; return 0; }
		done
	done
	return 1
}

# Интерфейс, через который роутер выходит в интернет
wan_dev() {
	ip -4 route show default 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n 1
}

# Конечный сервер выхода: через selector/urltest — до настоящего сервера
ip_leaf() { # тег
	il_t=$1
	for il_i in 1 2 3 4; do
		il_r=$(clash_get "/proxies/$il_t")
		case "$(jsonfilter -s "$il_r" -e '@.type' 2>/dev/null)" in
			Selector|URLTest|Fallback) il_t=$(jsonfilter -s "$il_r" -e '@.now' 2>/dev/null) ;;
			'') return 1 ;;
			*) echo "$il_t"; return 0 ;;
		esac
		[ -n "$il_t" ] || return 1
	done
	return 1
}

# Серверы для маленького конфига: сам сервер и (если он идёт через другую секцию) цепочка — на их текущие серверы.
# Без ссылок на DNS основного конфига. Вывод — объекты outbound через запятую.
ip_outbounds() { # тег
	io_t=$1
	io_all=""
	for io_i in 1 2 3 4; do
		io_o=$(jsonfilter -i "$IP_CFG" -e "@.outbounds[@.tag=\"$io_t\"]" 2>/dev/null)
		[ -n "$io_o" ] || return 1
		io_o=$(printf '%s' "$io_o" | sed -E 's/"domain_resolver": *\{[^}]*\} *,?//; s/"domain_resolver": *"[^"]*" *,?//; s/, *\}$/ }/')
		io_d=$(jsonfilter -s "$io_o" -e '@.detour' 2>/dev/null)
		io_l=""
		if [ -n "$io_d" ]; then
			io_l=$(ip_leaf "$io_d") || return 1
			io_o=$(printf '%s' "$io_o" | sed "s/\"detour\": *\"$io_d\"/\"detour\": \"$io_l\"/")
		fi
		io_all="$io_all${io_all:+,}$io_o"
		if [ -z "$io_l" ]; then
			printf '%s' "$io_all"
			return 0
		fi
		io_t=$io_l
	done
	return 1
}

# Вся цепочка, через которую сейчас выходит секция: её сервер и текущие серверы секций, через которые она идёт.
# Меняется любой из них (автовыбор нашёл сервер быстрее) — выход перемеряем.
ip_chain_key() { # тег конечного сервера
	ick_k=$1
	ick_t=$1
	for ick_i in 1 2 3 4; do
		ick_d=$(jsonfilter -i "$IP_CFG" -e "@.outbounds[@.tag=\"$ick_t\"].detour" 2>/dev/null)
		[ -n "$ick_d" ] || break
		ick_t=$(ip_leaf "$ick_d") || break
		ick_k="$ick_k>$ick_t"
	done
	echo "$ick_k"
}

ip_probe_section() { # секция → JSON в $IP_DIR/<секция>.json
	ips_f="$IP_DIR/$1"
	if [ "$(opt "$1" connection_type)" = "vpn" ]; then
		ips_leaf="vpn:$(opt "$1" interface)"
	else
		ips_leaf=$(ip_leaf "$1-out") || return 1
	fi
	IP_CFG=$(uci -q get podkop.settings.config_path)
	[ -n "$IP_CFG" ] || IP_CFG=/etc/sing-box/config.json
	ips_key=$ips_leaf
	[ "${ips_leaf%%:*}" = "vpn" ] || ips_key=$(ip_chain_key "$ips_leaf")
	# Свежий результат для того же сервера — не повторяем
	if [ "$(cat "$ips_f.leaf" 2>/dev/null)" = "$ips_key" ] && [ -f "$ips_f.json" ] && \
		[ $(( $(date +%s) - $(date -r "$ips_f.json" +%s 2>/dev/null || echo 0) )) -lt "$IP_EVERY" ]; then
		return 0
	fi
	ips_r=""
	if [ "${ips_leaf%%:*}" = "vpn" ]; then
		ips_r=$(ip_fetch "${ips_leaf#vpn:}")
	else
		# Хватит ли памяти на второй, маленький sing-box
		mem_second || return 1
		ips_o=$(ip_outbounds "$ips_leaf") || return 1
		printf '{"log":{"level":"panic"},"outbounds":[%s]}' "$ips_o" > "$IP_DIR/mini.json"
		# Не дольше 15 секунд: замер идёт в быстром цикле, мёртвый сервер не должен его держать
		sing-box tools fetch -c "$IP_DIR/mini.json" -o "$ips_leaf" "$IP_URL" > "$IP_DIR/fetch.out" 2>/dev/null &
		ips_p=$!
		( sleep 15; kill "$ips_p" 2>/dev/null ) &
		ips_k=$!
		wait "$ips_p" 2>/dev/null
		kill "$ips_k" 2>/dev/null
		ips_r=$(cat "$IP_DIR/fetch.out" 2>/dev/null)
		rm -f "$IP_DIR/fetch.out"
		rm -f "$IP_DIR/mini.json"
	fi
	ips_j=$(ip_norm "$ips_r") || ips_j=$(printf '{"error":"не удалось определить: сервер не отвечает","ts":%s}' "$(date +%s)")
	echo "$ips_j" > "$ips_f.json"
	echo "$ips_key" > "$ips_f.leaf"
}

ip_tick() {
	[ -f "$SVC_OFF" ] && return 0
	mkdir -p "$IP_DIR"
	if [ ! -f "$IP_DIR/wan.json" ] || [ $(( $(date +%s) - $(date -r "$IP_DIR/wan.json" +%s 2>/dev/null || echo 0) )) -ge "$IP_EVERY" ]; then
		ip_d=$(wan_dev)
		[ -n "$ip_d" ] && ip_w=$(ip_norm "$(ip_fetch "$ip_d")") && echo "$ip_w" > "$IP_DIR/wan.json"
	fi
	pidof sing-box >/dev/null || return 0
	clash_api_addr
	[ -n "$CLASH_ADDR" ] || return 0
	for s in $(podkop_sections); do
		case "$(opt "$s" connection_type)" in
			proxy|vpn) ip_probe_section "$s" ;;
		esac
	done
}

ip_json() { # файл → JSON или null
	if [ -s "$1" ]; then cat "$1"; else printf 'null'; fi
}

# ---------- «Никогда напрямую» ----------
# Домены секций с этим флажком dnsmasq разрешает только через DNS podkop (127.0.0.42). Пока podkop работает,
# всё как обычно; если podkop остановлен или перезапускается — эти домены не разрешаются вовсе, и соединения
# не уходят в обычный интернет. Свой файл серверов dnsmasq (servers-file): podkop его не трогает.
STRICT_DIR="$CONF_DIR/strict"
STRICT_FILE="$CONF_DIR/strict.servers"
STRICT_PREV="$CONF_DIR/strict.prev" # чей файл стоял в serversfile до нас

# Слова списка секции так же, как их разбирает podkop: через запятую, пробел или с новой строки, «//» до конца строки это комментарий
strict_words() { # секция
	case "$(opt "$1" user_domain_list_type)" in
		text) opt "$1" user_domains_text ;;
		dynamic) opt "$1" user_domains ;;
	esac | sed 's#//.*##' | tr -d '\r' | tr ', \t' '\n\n\n' | grep .
}

STRICT_RE='^[a-z0-9]([a-z0-9-]*[a-z0-9])?([.][a-z0-9]([a-z0-9-]*[a-z0-9])?)*$'

strict_domains() { # секция → домены по одному в строке
	strict_words "$1" | tr 'A-Z' 'a-z' | sed 's/^\*\.//; s/^\.//' | grep -E "$STRICT_RE"
}

strict_bad() { # секция → что в списке не похоже на домен: движок такие слова пропускает, защиты для них нет
	if tim_core; then
		strict_words "$1" | tr 'A-Z' 'a-z' | sed 's/^\*\.//; s/^\.//' | grep -vE "$STRICT_RE"
	else
		strict_words "$1" | sed 's/^\.//' | grep -vE "$STRICT_RE"
	fi
}

# Не killall: скрипт /etc/init.d/dnsmasq носит то же имя, и сигнал обрывал бы его перезапуск
dnsmasq_hup() {
	for dh_p in $(pidof dnsmasq); do
		case "$(readlink "/proc/$dh_p/exe")" in */dnsmasq) kill -HUP "$dh_p" 2>/dev/null ;; esac
	done
}

# Место для файла в dnsmasq одно, и его мог занять блокировщик рекламы. Его настройку запоминаем и возвращаем
strict_file_back() {
	uci -q delete dhcp.@dnsmasq[0].serversfile
	if [ -s "$STRICT_PREV" ]; then
		uci set "dhcp.@dnsmasq[0].serversfile=$(cat "$STRICT_PREV")"
		rm -f "$STRICT_PREV"
	fi
	return 0
}

strict_sync() {
	ss_new=""
	for ss_f in "$STRICT_DIR"/*; do
		[ -e "$ss_f" ] || continue
		ss_s=${ss_f##*/}
		if ! is_section "$ss_s"; then
			# Отметку не удаляем: секция может вернуться (переустановка podkop, правка в LuCI). Сообщаем один раз
			if [ ! -s "$ss_f" ]; then
				echo lost > "$ss_f"
				podkop_note_event "секции $ss_s больше нет, её «Никогда напрямую» сейчас ничего не защищает. Если секцию переименовали на роутере, отметьте защиту заново"
			fi
			continue
		fi
		[ -s "$ss_f" ] && : > "$ss_f"
		ss_new="$ss_new$(strict_domains "$ss_s" | sed 's#.*#server=/&/127.0.0.42#')
"
	done
	ss_new=$(printf '%s' "$ss_new" | sed '/^$/d' | sort -u)
	ss_cur=$(uci -q get dhcp.@dnsmasq[0].serversfile)
	if [ -z "$ss_new" ]; then
		if [ "$ss_cur" = "$STRICT_FILE" ]; then
			strict_file_back
			uci commit dhcp
			rm -f "$STRICT_FILE"
			/etc/init.d/dnsmasq restart >/dev/null 2>&1
			watch_check silent
			log "«никогда напрямую»: выключено"
		fi
		return 0
	fi
	[ "$ss_new" = "$(cat "$STRICT_FILE" 2>/dev/null)" ] && [ "$ss_cur" = "$STRICT_FILE" ] && return 0
	mkdir -p "$CONF_DIR"
	printf '%s\n' "$ss_new" > "$STRICT_FILE"
	chmod 755 "$CONF_DIR"
	chmod 644 "$STRICT_FILE" # dnsmasq перечитывает его уже не от root
	if [ "$ss_cur" != "$STRICT_FILE" ]; then
		if [ -n "$ss_cur" ] && [ "$ss_cur" != "$(cat "$STRICT_PREV" 2>/dev/null)" ]; then
			printf '%s' "$ss_cur" > "$STRICT_PREV"
			podkop_note_event "«Никогда напрямую» занял в DNS роутера место файла $ss_cur. Если это файл блокировщика рекламы, блокировка сейчас не действует. Выберите в блокировщике другой режим dnsmasq или снимите «Никогда напрямую»"
		fi
		uci set "dhcp.@dnsmasq[0].serversfile=$STRICT_FILE"
		uci commit dhcp
		/etc/init.d/dnsmasq restart >/dev/null 2>&1
		watch_check silent
	else
		dnsmasq_hup
	fi
	log "«никогда напрямую»: доменов $(printf '%s\n' "$ss_new" | wc -l)"
}

strict_off() { # при удалении агента
	if [ "$(uci -q get dhcp.@dnsmasq[0].serversfile)" = "$STRICT_FILE" ]; then
		strict_file_back
		uci commit dhcp
		/etc/init.d/dnsmasq restart >/dev/null 2>&1
	fi
	rm -rf "$STRICT_FILE" "$STRICT_DIR"
}

# Проход по всем подпискам (раз в цикл агента)
# Сменился движок sing-box (поставили podkop-engine или вернули обычный) — подписки перечитать сразу:
# от движка зависит, какие серверы подходят (xhttp)
sub_engine_check() {
	sec_e=$(sb_engine && echo 1 || echo 0)
	tim_core && sec_e=2
	[ "$(cat "$CONF_DIR/engine" 2>/dev/null)" = "$sec_e" ] && return
	echo "$sec_e" > "$CONF_DIR/engine"
	for sec_st in "$SUB_DIR"/*.stat; do
		[ -f "$sec_st" ] && sed -i 's/ [0-9]*$/ 0/' "$sec_st"
	done
	rm -f "$RUN_DIR"/sub_*.ts
}

subs_tick() {
	[ -f "$SVC_OFF" ] && return 0
	[ -d "$SUB_DIR" ] || return 0
	sub_engine_check
	t_now=$(date +%s)
	t_any=0
	clash_api_addr
	for u in "$SUB_DIR"/*.url; do
		[ -f "$u" ] || continue
		st_s=$(basename "$u" .url)
		is_section "$st_s" || continue
		[ "$(opt "$st_s" connection_type)" = "proxy" ] || continue
		SUB_CHANGED=0
		sub_tick_one "$st_s"
		[ "$SUB_CHANGED" = 1 ] && t_any=1
	done
	if [ "$t_any" = 1 ]; then
		uci commit podkop
		podkop_apply
		PODKOP_CHANGED=0
		watch_check silent
	fi
}

# Сведения о подписке секции для панели (JSON) — без ссылки и ключей
sub_json() { # секция
	js_f="$SUB_DIR/$1"
	if [ ! -s "$js_f.url" ]; then
		printf 'null'
		return
	fi
	js_stat=$(cat "$js_f.stat" 2>/dev/null)
	js_tag="$1-urltest-out"
	js_pf="$RUN_DIR/sub_$1.proxies"
	js_mf="$RUN_DIR/sub_$1.map"
	clash_get "/proxies" > "$js_pf" 2>/dev/null
	sub_members "$1" > "$js_mf"
	# Группа либо на автовыборе (тогда сервер назначает urltest), либо на сервере, выбранном вручную
	js_sel=$(jsonfilter -i "$js_pf" -e "@.proxies[\"$1-out\"].now" 2>/dev/null)
	if [ -z "$js_sel" ] || [ "$js_sel" = "$js_tag" ]; then
		js_sel=$(jsonfilter -i "$js_pf" -e "@.proxies[\"$js_tag\"].now" 2>/dev/null)
	fi
	# Серверы группы podkop называет <секция>-<номер>-out по порядку ссылок. Сопоставляем по адресу И названию:
	# у провайдера под одним адресом бывает несколько серверов, и по одному адресу «сейчас» досталось бы всем
	js_tm="$RUN_DIR/sub_$1.tags"
	js_i=0
	uci -q get "podkop.$1.urltest_proxy_links" | tr ' ' '\n' | grep . | while IFS= read -r js_l; do
		js_i=$((js_i + 1))
		printf '%s|%s|%s\n' "$1-$js_i-out" "$(host_of "$js_l")" "$(urldecode "${js_l#*#}" | tr -d '|')"
	done > "$js_tm"
	js_servers=""
	js_nowhost=""
	js_nowdone=""
	while IFS='|' read -r js_host js_type js_name; do
		js_m=$(awk -F'|' -v h="$js_host" -v n="$js_name" '$2 == h && $3 == n { print $1; exit }' "$js_tm")
		# Такого тега в sing-box нет (другая схема имён) — как раньше, по адресу
		if [ -z "$js_m" ] || ! grep -q "^$js_m|" "$js_mf"; then
			js_m=$(awk -F'|' -v h="$js_host" '$2 == h { print $1; exit }' "$js_mf")
		fi
		js_d=""
		js_in=false
		js_now=false
		if [ -n "$js_m" ]; then
			js_in=true
			js_d=$(jsonfilter -i "$js_pf" -e "@.proxies[\"$js_m\"].history[*].delay" 2>/dev/null | tail -n 1)
			if [ "$js_m" = "$js_sel" ] && [ -z "$js_nowdone" ]; then
				js_now=true
				js_nowhost=$js_host
				js_nowdone=1
			fi
		fi
		js_servers="$js_servers${js_servers:+,}$(printf '{"host":%s,"type":%s,"name":%s,"delay":%s,"now":%s,"in":%s}' \
			"$(json_str "$js_host")" "$(json_str "$js_type")" "$(json_str "$js_name")" "$(json_num "$js_d")" "$js_now" "$js_in")"
	done < "$js_f.names"
	rm -f "$js_pf" "$js_mf" "$js_tm"
	js_pin=$(cat "$js_f.pin" 2>/dev/null)
	js_skip=""
	[ -s "$js_f.skipped" ] && while IFS='|' read -r js_host js_type js_name js_why; do
		js_skip="$js_skip${js_skip:+,}$(printf '{"host":%s,"type":%s,"name":%s,"why":%s}' "$(json_str "$js_host")" "$(json_str "$js_type")" "$(json_str "$js_name")" "$(json_str "$js_why")")"
	done < "$js_f.skipped"
	set -- "$1" $js_stat
	printf '{"total":%s,"usable":%s,"updated":%s,"exclude":%s,"only":%s,"fallback":%s,"fb":%s,"pin":%s,"pin_name":%s,"pick":%s,"policy":%s,"sticky":%s,"switch":%s,"slow":%s,"device":%s,"error":%s,"now":%s,"servers":[%s],"skipped":[%s],"engine":%s,"proto_off":%s,"kinds":%s}' \
		"$(json_num "$2")" "$(json_num "$3")" "$(json_num "$4")" \
		"$(json_str "$(cat "$js_f.exclude" 2>/dev/null)")" \
		"$(json_str "$(cat "$js_f.only" 2>/dev/null)")" \
		"$(json_str "$(cat "$js_f.fallback" 2>/dev/null || echo any)")" \
		"$([ -f "$js_f.fb" ] && echo true || echo false)" \
		"$(json_str "${js_pin%%|*}")" "$(json_str "$([ -n "$js_pin" ] && echo "${js_pin#*|}")")" \
		"$(json_str "$(cat "$js_f.pick" 2>/dev/null)")" \
		"$(json_str "$(cat "$js_f.policy" 2>/dev/null || echo 6h)")" \
		"$([ -f "$js_f.sticky" ] && echo true || echo false)" \
		"$(json_str "$(cat "$js_f.switch" 2>/dev/null || echo calm)")" \
		"$(json_str "$(cat "$js_f.slow" 2>/dev/null || echo 2000)")" \
		"$(json_str "Android $(sub_model)")" \
		"$(json_str "$(cat "$js_f.err" 2>/dev/null)")" \
		"$(json_str "$js_nowhost")" "$js_servers" "$js_skip" "$(sb_engine && echo true || echo false)" \
		"$(json_str "$(cat "$js_f.proto" 2>/dev/null)")" "$(json_str "$(cat "$js_f.kinds" 2>/dev/null)")"
}

# Установка без кода из кабинета: роутер сам придумал код и показал ссылку. Пока владелец не открыл её
# и не привязал роутер, на сервер уходит только сам код, без данных о роутере.
link_url() {
	printf '%s/link.php?c=%s' "$SERVER" "$INVITE"
}

link_ready() {
	mkdir -p "$RUN_DIR"
	printf '{"code":%s}' "$(json_str "$INVITE")" > "$RUN_DIR/link.json"
	[ "$(jsonfilter -s "$(http_post link "$RUN_DIR/link.json")" -e '@.ready' 2>/dev/null)" = "true" ]
}

register() {
	mkdir -p "$RUN_DIR"
	{
		printf '{"invite":%s,"info":' "$(json_str "$INVITE")"
		info_json
		printf '}'
	} > "$RUN_DIR/register.json"
	sed 's/^{"invite":"[^"]*"/{"invite":"СКРЫТО"/' "$RUN_DIR/register.json" | sent_keep register
	resp=$(http_post register "$RUN_DIR/register.json")
	rm -f "$RUN_DIR/register.json"
	t=$(jsonfilter -s "$resp" -e '@.token' 2>/dev/null)
	case "$t" in
		''|*[!0-9a-f]*)
			if [ "$(jsonfilter -s "$resp" -e '@.error' 2>/dev/null)" = "invite_required" ]; then
				log "сервер не принял роутер: нужен действующий код приглашения. Получите команду установки в панели и запустите её заново"
			else
				log "регистрация не удалась: ${resp:-сервер недоступен}"
			fi
			return 1
			;;
	esac
	TOKEN=$t
	INVITE=""
	LINK=""
	save_conf
	sent_note "роутер зарегистрирован на $SERVER"
	if [ "$(jsonfilter -s "$resp" -e '@.status' 2>/dev/null)" = "active" ]; then
		log "роутер привязан к кабинету на $SERVER"
	else
		log "зарегистрирован на $SERVER, подтвердите роутер в панели («Ждут подтверждения»)"
	fi
}

# Только один выход на связь за раз (служба и ручной «tim-agent sync» не должны пересекаться)
sync_lock() {
	l="$RUN_DIR/sync.lock"
	mkdir -p "$RUN_DIR"
	if ! mkdir "$l" 2>/dev/null; then
		p=$(cat "$l/pid" 2>/dev/null)
		[ -n "$p" ] || { sleep 1; p=$(cat "$l/pid" 2>/dev/null); } # хозяин мог ещё не записать номер
		[ -n "$p" ] && kill -0 "$p" 2>/dev/null && return 1
		# Старую блокировку переименовываем: это удаётся только одному. Если под руку попала чужая свежая, возвращаем
		mv "$l" "$l.$$" 2>/dev/null || return 1
		if [ "$(cat "$l.$$/pid" 2>/dev/null)" != "$p" ]; then
			[ -d "$l" ] || mv "$l.$$" "$l"
			rm -rf "$l.$$"
			return 1
		fi
		rm -rf "$l.$$"
		mkdir "$l" 2>/dev/null || return 1
	fi
	echo $$ > "$l/pid"
}

sync_unlock() {
	rm -rf "$RUN_DIR/sync.lock"
}

sync_once() {
	if ! sync_lock; then
		log "другой выход на связь ещё идёт, пропускаю"
		return 1
	fi
	sync_once_inner
	rc=$?
	sync_unlock
	return $rc
}

sync_once_inner() {
	if [ -z "$TOKEN" ]; then
		if [ -n "$LINK" ] && ! link_ready; then
			STATUS=link
			return 1
		fi
		register || return 1
	fi
	mkdir -p "$RUN_DIR"
	watch_check report
	login_check
	if [ -s "$RESULTS" ]; then
		(umask 077; cat "$RESULTS" >> "$RESULTS.sending")
		rm -f "$RESULTS"
	fi
	if [ -s "$EVENTS" ]; then
		(umask 077; cat "$EVENTS" >> "$EVENTS.sending")
		rm -f "$EVENTS"
	fi
	body="$RUN_DIR/sync.json"
	{
		printf '{"info":'
		info_json
		printf ',"local":'
		local_json
		printf ',"sections":'
		sections_json
	} > "$body.head"
	{ cat "$body.head"; printf ',"results":'; results_json; printf ',"events":'; events_json; printf '}'; } > "$body"
	{ cat "$body.head"; printf ',"results":'; results_json hide; printf ',"events":'; events_json; printf '}'; } | sent_keep sync
	if [ -s "$RESULTS.sending" ] || [ -s "$SECRET_RESULTS" ] || [ -s "$EVENTS.sending" ]; then
		sent_keep event < "$SENT_DIR/sync"
	fi

	resp=$(http_post sync "$body")
	rm -f "$body" "$body.head"
	if [ -z "$resp" ]; then
		log "сервер $SERVER недоступен"
		return 1
	fi
	if [ "$(jsonfilter -s "$resp" -e '@.error' 2>/dev/null)" = "unknown_token" ]; then
		log "сервер не знает этот роутер, регистрируюсь заново"
		TOKEN=""
		save_conf
		return 1
	fi
	STATUS=$(jsonfilter -s "$resp" -e '@.status' 2>/dev/null)
	if [ -z "$STATUS" ]; then
		log "непонятный ответ сервера: $(printf '%s' "$resp" | head -c 200)"
		return 1
	fi
	[ -s "$SECRET_RESULTS" ] && sent_note "по запросу с сайта отправлены ключи"
	rm -f "$RESULTS.sending" "$EVENTS.sending" "$SECRET_RESULTS"
	date '+%Y-%m-%d %H:%M:%S' > "$RUN_DIR/last_sync"
	echo "$STATUS" > "$RUN_DIR/status"
	svc_seen "$resp"

	i=$(jsonfilter -s "$resp" -e '@.interval' 2>/dev/null)
	case "$i" in
		''|*[!0-9]*) ;;
		*) [ "$i" -ge 30 ] && INTERVAL=$i ;;
	esac

	if [ "$STATUS" = "active" ]; then
		perms_first "$resp"
		lan_watch_save "$resp"
		run_tasks "$resp"
	fi
	return 0
}

# ---------- Задачи ----------

task_field() {
	jsonfilter -s "$TASKS_RESP" -e "@.tasks[$TASK_IDX].$1" 2>/dev/null
}

run_tasks() {
	TASKS_RESP=$1
	TASK_IDX=0
	for id in $(jsonfilter -s "$TASKS_RESP" -e '@.tasks[*].id' 2>/dev/null); do
		case "$id" in
			''|*[!0-9]*) TASK_IDX=$((TASK_IDX + 1)); continue ;;
		esac
		type=$(task_field type)
		log "задача #$id: $type"
		# «Только чтение»: можно прислать отчёт или ключи (на них своё разрешение) и убавить права, остальное меняет роутер
		ro_ok=0
		case "$type" in upload_report|show_keys|perm_off) ro_ok=1 ;; esac
		if [ "$ro_ok" = 0 ] && readonly_on; then
			add_result "$id" false "на роутере включено «Только чтение». Снимите галочку в LuCI: Службы → Тим-роутеры"
			TASK_IDX=$((TASK_IDX + 1))
			continue
		fi
		case "$type" in
			set_wifi) need=wifi ;;
			set_net) need=net ;;
			pin_ip) need=devices ;;
			show_keys) need=keys ;;
			*) need="" ;;
		esac
		if [ -n "$need" ] && ! perm_on "$need"; then
			add_result "$id" false "на роутере это не разрешено ($(perm_title "$need")). Включить можно только на самом роутере: LuCI, Службы → Тим-роутеры, или команда tim-agent setup"
			TASK_IDX=$((TASK_IDX + 1))
			continue
		fi
		case "$type" in
			perm_off) t_perm_off "$id" ;;
			set_wifi) t_set_wifi "$id" ;;
			set_net) t_set_net "$id" ;;
			pin_ip) t_pin_ip "$id" ;;
			set_key) t_set_key "$id" ;;
			add_domains|remove_domains) t_domains "$id" "$type" ;;
			set_community) t_community "$id" ;;
			create_section) t_create_section "$id" ;;
			delete_section) t_delete_section "$id" ;;
			apply_config) t_apply_config "$id" ;;
			upload_report) t_report "$id" ;;
			update) t_update "$id" ;;
			update_podkop) t_update_podkop "$id" ;;
			refresh_subscription) t_refresh_subscription "$id" ;;
			sub_switch) t_sub_switch "$id" ;;
			reboot) t_reboot "$id" ;;
			show_keys) t_show_keys "$id" ;;
			set_timezone) t_set_timezone "$id" ;;
			*) add_result "$id" false "агент $VERSION не знает задачу «$type» — обновите скрипты" ;;
		esac
		TASK_IDX=$((TASK_IDX + 1))
	done
	[ "$NEED_RESTART" = 1 ] && podkop_apply
	# Изменения, сделанные по задачам из панели, — не «чужие»: только запоминаем
	watch_check silent
	# Устройства могли запомнить «прямые» адреса доменов, которые теперь идут через прокси, —
	# переподключаем их (это делает сторож, один раз после всех изменений)
	if [ "$PODKOP_CHANGED" = 1 ]; then
		PODKOP_CHANGED=0
		if [ -x /usr/bin/inet-watchdog ]; then
			log "переподключаю устройства после изменений"
			/usr/bin/inet-watchdog reset-clients "после изменений с сервера" >/dev/null 2>&1
		fi
	fi
}

valid_name() {
	case "$1" in
		''|[0-9_]*|*[!A-Za-z0-9_]*) return 1 ;;
	esac
	[ ${#1} -le 30 ]
}

is_section() {
	valid_name "$1" && [ "$(uci -q get "podkop.$1")" = "section" ]
}

valid_key() {
	[ ${#1} -le 4096 ] || return 1
	[ "$(printf '%s' "$1" | wc -l)" -eq 0 ] || return 1
	printf '%s' "$1" | grep -q "[[:space:]\"'\\\\]" && return 1
	case "$1" in
		hy2://?*|hysteria2://?*|vless://?*|vmess://?*|ss://?*|trojan://?*|tuic://?*|socks4://?*|socks5://?*|anytls://?*) return 0 ;;
	esac
	return 1
}

valid_domain() {
	case "$1" in
		''|*[!a-z0-9.-]*|.*|*.|*..*) return 1 ;;
		*.*|??|xn--*) return 0 ;; # зона целиком: ru, xn--p1ai
	esac
	return 1
}

# Применение настроек podkop. Если podkop уже работает — мягкий reload: он не трогает DNS роутера,
# и устройства не получают «прямые» адреса на время перезапуска (их потом не исправить без
# переподключения). Полный restart — только если podkop не работает.
# «Скачивать списки через прокси/VPN»: секция должна существовать и быть прокси или VPN,
# иначе podkop собрал бы неработающий конфиг — тогда галочку снимаем
dl_proxy_ok() {
	[ "$(uci -q get podkop.settings.download_lists_via_proxy)" = 1 ] || return 0
	dl_s=$(uci -q get podkop.settings.download_lists_via_proxy_section)
	is_section "$dl_s" && case "$(opt "$dl_s" connection_type)" in proxy|vpn) return 0 ;; esac
	return 1
}
dl_proxy_guard() {
	dl_proxy_ok && return 1
	uci set podkop.settings.download_lists_via_proxy=0
	log "секции «$dl_s» для скачивания списков больше нет, скачивание через прокси выключено"
	return 0
}

podkop_apply() {
	dl_proxy_guard
	uci commit podkop
	# Сначала защита «Никогда напрямую», потом перезапуск: новый домен не должен успеть открыться напрямую
	strict_sync
	PODKOP_CHANGED=1
	case " $(uci -q get dhcp.@dnsmasq[0].server) " in
		*" 127.0.0.42 "*)
			if pidof sing-box >/dev/null; then
				/etc/init.d/podkop reload >/dev/null 2>&1
				NEED_RESTART=0
				return
			fi
			;;
	esac
	/etc/init.d/podkop restart >/dev/null 2>&1
	NEED_RESTART=0
}

# Для задач, которым не нужна проверка сразу: перезапуск podkop один раз после всех задач
podkop_apply_later() {
	dl_proxy_guard
	uci commit podkop
	NEED_RESTART=1
	PODKOP_CHANGED=1
}

# Ждём до ~70 с, пока секция заработает после перезапуска podkop
wait_section() {
	for i in 1 2 3 4 5 6; do
		sleep 8
		clash_api_addr
		section_delay "$1" 1
		[ -n "$DELAY" ] && return 0
	done
	return 1
}

t_set_key() {
	id=$1
	s=$(task_field section)
	key=$(task_field key)
	ob=$(task_field outbound)
	force=$(task_field force)
	if ! is_section "$s"; then
		add_result "$id" false "на роутере нет секции $s"
		return
	fi
	rm -rf "$RUN_DIR/changed_keys" "$RUN_DIR/rollback"
	if [ -n "$ob" ]; then
		# Секция в цепочке: сервер прислал ключ уже в виде outbound с «через что»
		if ! valid_outbound "$s" "$ob"; then
			add_result "$id" false "неверная настройка цепочки для $s"
			return
		fi
		snapshot_key "$s"
		set_outbound "$s" "$ob"
	else
		if [ "$(opt "$s" proxy_config_type)" != "url" ]; then
			add_result "$id" false "в секции $s ключ задан не ссылкой, агент его не меняет"
			return
		fi
		if ! valid_key "$key"; then
			add_result "$id" false "ключ не похож на ссылку прокси"
			return
		fi
		snapshot_key "$s"
		uci set "podkop.$s.proxy_string=$key"
	fi
	podkop_apply
	if [ "$force" = "true" ] || [ "$force" = "1" ]; then
		rm -rf "$RUN_DIR/changed_keys" "$RUN_DIR/rollback"
		add_result "$id" true "ключ применён без проверки"
		return
	fi
	check_changed_keys
	if [ "$KEY_ROLLED" = 1 ]; then
		add_result "$id" false "${KEY_NOTES#; }"
	else
		add_result "$id" true "${KEY_NOTES#; }"
	fi
}

t_domains() {
	id=$1
	mode=$2
	s=$(task_field section)
	if ! is_section "$s"; then
		add_result "$id" false "на роутере нет секции $s"
		return
	fi
	list=""
	bad=""
	for d in $(task_field 'domains[*]'); do
		if valid_domain "$d"; then
			list="$list $d"
		else
			bad="$bad $d"
		fi
	done
	if [ -z "$list" ]; then
		add_result "$id" false "нет правильных доменов"
		return
	fi

	if [ "$(opt "$s" user_domain_list_type)" = "dynamic" ]; then
		for d in $list; do
			uci -q del_list "podkop.$s.user_domains=$d"
			[ "$mode" = "add_domains" ] && uci add_list "podkop.$s.user_domains=$d"
		done
	else
		cur=$(opt "$s" user_domains_text)
		for d in $list; do
			cur=$(printf '%s\n' "$cur" | grep -vxF "$d")
		done
		if [ "$mode" = "add_domains" ]; then
			for d in $list; do
				cur="$cur
$d"
			done
		fi
		cur=$(printf '%s\n' "$cur" | sed '/^[[:space:]]*$/d')
		if [ -n "$cur" ]; then
			uci set "podkop.$s.user_domain_list_type=text"
			uci set "podkop.$s.user_domains_text=$cur"
		else
			uci set "podkop.$s.user_domain_list_type=disabled"
			uci -q delete "podkop.$s.user_domains_text"
		fi
	fi
	podkop_apply_later
	n=$(echo $list | wc -w)
	if [ "$mode" = "add_domains" ]; then msg="добавлено доменов: $n"; else msg="убрано доменов: $n"; fi
	[ -n "$bad" ] && msg="$msg; пропущены:$bad"
	add_result "$id" true "$msg"
}

t_community() {
	id=$1
	s=$(task_field section)
	if ! is_section "$s"; then
		add_result "$id" false "на роутере нет секции $s"
		return
	fi
	uci -q delete "podkop.$s.community_lists"
	set_lists=""
	for l in $(task_field 'lists[*]'); do
		case "$l" in
			''|*[!a-z0-9_]*) continue ;;
		esac
		uci add_list "podkop.$s.community_lists=$l"
		set_lists="$set_lists $l"
	done
	podkop_apply_later
	add_result "$id" true "готовые списки:${set_lists:- нет}"
}

t_create_section() {
	id=$1
	name=$(task_field name)
	ctype=$(task_field ctype)
	key=$(task_field key)
	if ! valid_name "$name" || [ "$name" = "settings" ]; then
		add_result "$id" false "недопустимое имя секции"
		return
	fi
	if [ -n "$(uci -q get "podkop.$name")" ]; then
		add_result "$id" false "секция $name уже есть"
		return
	fi
	case "$ctype" in
		proxy)
			if ! valid_key "$key"; then
				add_result "$id" false "ключ не похож на ссылку прокси"
				return
			fi
			;;
		exclusion) ;;
		*)
			add_result "$id" false "неизвестный тип секции: $ctype"
			return
			;;
	esac
	domains=""
	for d in $(task_field 'domains[*]'); do
		valid_domain "$d" && domains="$domains
$d"
	done
	domains=$(printf '%s\n' "$domains" | sed '/^$/d')

	uci set "podkop.$name=section"
	uci set "podkop.$name.connection_type=$ctype"
	if [ "$ctype" = "proxy" ]; then
		uci set "podkop.$name.proxy_config_type=url"
		uci set "podkop.$name.proxy_string=$key"
		uci set "podkop.$name.enable_udp_over_tcp=0"
		uci set "podkop.$name.mixed_proxy_enabled=0"
		uci set "podkop.$name.resolve_real_ip_for_routing=0"
	fi
	if [ -n "$domains" ]; then
		uci set "podkop.$name.user_domain_list_type=text"
		uci set "podkop.$name.user_domains_text=$domains"
	else
		uci set "podkop.$name.user_domain_list_type=disabled"
	fi
	uci set "podkop.$name.user_subnet_list_type=disabled"
	podkop_apply

	if [ "$ctype" = "proxy" ]; then
		if wait_section "$name"; then
			add_result "$id" true "секция $name создана, прокси работает ($DELAY мс)"
		else
			add_result "$id" true "секция $name создана, но прокси пока не отвечает ($DELAY_ERR)"
		fi
	else
		add_result "$id" true "секция $name создана"
	fi
}

# Имя сетевого интерфейса Linux (wg0, awg0, tun0, ovpn …): до 15 символов
valid_iface() {
	case "$1" in
		''|*[!A-Za-z0-9_.-]*) return 1 ;;
	esac
	[ ${#1} -le 15 ]
}

valid_subnet() {
	case "$1" in
		''|*[!0-9./]*) return 1 ;;
		*.*.*.*) return 0 ;;
	esac
	return 1
}

# Адрес домашнего устройства или часть домашней сети: только настоящий IPv4, маска от /8
valid_device() {
	printf '%s\n' "$1" | awk -F/ '
		NF > 2 || $1 !~ /^[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+$/ { exit 1 }
		NF == 2 && ($2 !~ /^[0-9]+$/ || $2 < 8 || $2 > 32) { exit 1 }
		{ split($1, o, "."); for (i = 1; i <= 4; i++) if (o[i] > 255) exit 1 }'
}

valid_url() {
	case "$1" in
		http://?*|https://?*) ;;
		*) return 1 ;;
	esac
	! printf '%s' "$1" | grep -q "[[:space:]\"'\\\\]"
}

# Список в виде текста (по строке) или выключен, если пусто
set_text_list() { # секция опция_типа опция_текста значение
	uci -q delete "podkop.$1.${3%_text}"
	if [ -n "$4" ]; then
		uci set "podkop.$1.$2=text"
		uci set "podkop.$1.$3=$4"
	else
		uci set "podkop.$1.$2=disabled"
		uci -q delete "podkop.$1.$3"
	fi
}

sec_field() {
	task_field "sections[$SEC_IDX].$1"
}

# ---------- Ключи, цепочки и откат ----------

# Готовый outbound sing-box от сервера (для цепочек «секция через секцию»).
# Проверяем: одна строка, понятный тип, тег = <секция>-out, detour — на другую существующую секцию.
valid_outbound() { # секция json
	[ -n "$2" ] && [ "$(printf '%s' "$2" | wc -l)" -eq 0 ] || return 1
	case "$(jsonfilter -s "$2" -e '@.type' 2>/dev/null)" in
		hysteria2|vless|trojan|shadowsocks|socks|vmess|tuic) ;;
		*) return 1 ;;
	esac
	[ "$(jsonfilter -s "$2" -e '@.tag' 2>/dev/null)" = "$1-out" ] || return 1
	det=$(jsonfilter -s "$2" -e '@.detour' 2>/dev/null)
	if [ -n "$det" ]; then
		dn=${det%-out}
		[ "$det" = "$dn-out" ] && [ "$dn" != "$1" ] && is_section "$dn" || return 1
	fi
	return 0
}

# Переименовать секцию podkop: имя, тег в цепочке, ссылки из других секций, файлы подписки
section_rename() { # старое новое
	uci rename "podkop.$1=$2"
	ob=$(opt "$2" outbound_json)
	if [ -n "$ob" ]; then
		uci set "podkop.$2.outbound_json=$(printf '%s' "$ob" | sed "s/\"tag\"[[:space:]]*:[[:space:]]*\"$1-out\"/\"tag\":\"$2-out\"/")"
	fi
	for sr_s in $(podkop_sections); do
		[ "$sr_s" = "$2" ] && continue
		ob=$(opt "$sr_s" outbound_json)
		case "$ob" in
			*"\"$1-out\""*) uci set "podkop.$sr_s.outbound_json=$(printf '%s' "$ob" | sed "s/\"detour\"[[:space:]]*:[[:space:]]*\"$1-out\"/\"detour\":\"$2-out\"/")" ;;
		esac
	done
	for sr_f in "$SUB_DIR/$1".*; do
		[ -e "$sr_f" ] && mv "$sr_f" "$SUB_DIR/$2.${sr_f##*/$1.}"
	done
	[ -f "$STRICT_DIR/$1" ] && mv "$STRICT_DIR/$1" "$STRICT_DIR/$2"
	rm -f "$IP_DIR/$1".*
	for sr_f in "$RUN_DIR/sub_$1".*; do
		[ -e "$sr_f" ] && mv "$sr_f" "$RUN_DIR/sub_$2.${sr_f##*/sub_$1.}"
	done
	[ "$(uci -q get podkop.settings.download_lists_via_proxy_section)" = "$1" ] && uci set "podkop.settings.download_lists_via_proxy_section=$2"
	PODKOP_CHANGED=1
	log "секция $1 переименована в $2"
}

# Записать outbound в секцию
set_outbound() { # секция json
	uci set "podkop.$1.proxy_config_type=outbound"
	uci set "podkop.$1.outbound_json=$2"
	uci -q delete "podkop.$1.proxy_string"
}

# Поменять «через что» в уже заданном outbound JSON секции (как у KZ)
set_detour() { # секция новая_секция_или_пусто
	ob=$(opt "$1" outbound_json)
	ob=$(printf '%s\n' "$ob" | sed -E 's/,[[:space:]]*"detour"[[:space:]]*:[[:space:]]*"[^"]*"//; s/"detour"[[:space:]]*:[[:space:]]*"[^"]*"[[:space:]]*,?//')
	if [ -n "$2" ]; then
		is_section "$2" && [ "$2" != "$1" ] || return 1
		ob=$(printf '%s\n' "$ob" | sed -E '$ s/\}[[:space:]]*$/,"detour":"'"$2"'-out"}/')
	fi
	[ -n "$(jsonfilter -s "$ob" -e '@.type' 2>/dev/null)" ] || return 1
	uci set "podkop.$1.outbound_json=$ob"
}

# То же для секции с обычным ключом-ссылкой: в ссылке «через что» указать нельзя, поэтому берём готовый
# outbound, который podkop уже собрал из этого ключа. Ключ при этом с роутера не уходит
key_to_outbound() { # секция имя_секции_при_последнем_запуске_podkop
	ko_cfg=$(uci -q get podkop.settings.config_path)
	ob=$(jsonfilter -i "${ko_cfg:-/etc/sing-box/config.json}" -e "@.outbounds[@.tag=\"$2-out\"]" 2>/dev/null)
	ko_srv=$(jsonfilter -s "$ob" -e '@.server' 2>/dev/null)
	[ -n "$ko_srv" ] || return 1
	case "$(opt "$1" proxy_string)" in
		*"$ko_srv"*) ;;
		*) return 1 ;; # podkop ещё работает с другим ключом
	esac
	ob=$(printf '%s' "$ob" | sed -E 's/"domain_resolver": *\{[^}]*\} *,?//; s/"domain_resolver": *"[^"]*" *,?//; s/, *\}$/ }/; s/"tag": *"[^"]*"/"tag": "'"$1"'-out"/')
	valid_outbound "$1" "$ob" || return 1
	set_outbound "$1" "$ob"
}

# Снимок ключа секции до изменения — чтобы вернуть, если новый не заработает.
# Возвращать есть смысл, только если секция работала до изменения: иначе помечаем «dead».
snapshot_key() { # секция [new]
	d="$RUN_DIR/rollback"
	mkdir -p "$d"
	for o in proxy_config_type proxy_string outbound_json; do
		if v=$(uci -q get "podkop.$1.$o"); then
			printf '%s' "$v" > "$d/$1.$o"
		else
			rm -f "$d/$1.$o"
		fi
	done
	mark=$2
	if [ -z "$mark" ]; then
		[ -n "$CLASH_ADDR" ] || clash_api_addr
		section_delay "$1"
		[ -n "$DELAY" ] || mark=dead
	fi
	echo "$1|$mark" >> "$RUN_DIR/changed_keys"
}

restore_key() { # секция
	d="$RUN_DIR/rollback"
	for o in proxy_config_type proxy_string outbound_json; do
		if [ -f "$d/$1.$o" ]; then
			uci set "podkop.$1.$o=$(cat "$d/$1.$o")"
		else
			uci -q delete "podkop.$1.$o"
		fi
	done
	for rk_f in "$d/sub/$1".*; do
		[ -e "$rk_f" ] && cp -p "$rk_f" "$SUB_DIR/"
	done
	return 0
}

# Ключ из другой секции (готовые настройки с сайта: «какой ключ где использовать»). Сам ключ с роутера не уходит.
# Старые секции удаляются раньше, чем появляются новые, поэтому сначала откладываем ключи в память.
key_stash() { # секция
	ks_d="$RUN_DIR/keep/$1"
	(
		umask 077
		mkdir -p "$ks_d/sub"
		for o in proxy_config_type proxy_string outbound_json; do
			v=$(uci -q get "podkop.$1.$o") && printf '%s' "$v" > "$ks_d/$o"
		done
		for o in selector_proxy_links urltest_proxy_links; do
			uci -q -d '
' get "podkop.$1.$o" > "$ks_d/$o"
		done
		for o in url links names stat kinds skipped exclude proto; do
			[ -f "$SUB_DIR/$1.$o" ] && cp -p "$SUB_DIR/$1.$o" "$ks_d/sub/$o"
		done
	)
	return 0
}

key_take() { # секция откуда
	kt_d="$RUN_DIR/keep/$2"
	for o in proxy_config_type proxy_string outbound_json; do
		if [ -s "$kt_d/$o" ]; then
			uci set "podkop.$1.$o=$(sed "s/\"tag\"[[:space:]]*:[[:space:]]*\"$2-out\"/\"tag\":\"$1-out\"/" "$kt_d/$o")"
		else
			uci -q delete "podkop.$1.$o"
		fi
	done
	for o in selector_proxy_links urltest_proxy_links; do
		uci -q delete "podkop.$1.$o"
		while IFS= read -r v || [ -n "$v" ]; do
			[ -n "$v" ] && uci add_list "podkop.$1.$o=$v"
		done < "$kt_d/$o"
	done
	if [ -d "$RUN_DIR/rollback" ]; then
		mkdir -p "$RUN_DIR/rollback/sub"
		cp -p "$SUB_DIR/$1".* "$RUN_DIR/rollback/sub/" 2>/dev/null
	fi
	rm -f "$SUB_DIR/$1".*
	[ -s "$kt_d/sub/url" ] || return 0
	mkdir -p "$SUB_DIR"
	chmod 700 "$SUB_DIR"
	for o in "$kt_d/sub/"*; do
		cp -p "$o" "$SUB_DIR/$1.${o##*/}"
	done
	: > "$RUN_DIR/sub_$1.reselect"
}

# После podkop_apply: проверить изменённые ключи, неработающие — вернуть. Пишет KEY_NOTES, KEY_ROLLED.
check_changed_keys() {
	KEY_NOTES=""
	KEY_ROLLED=0
	[ -s "$RUN_DIR/changed_keys" ] || return 0
	while IFS='|' read -r s new; do
		[ -n "$s" ] || continue
		if wait_section "$s"; then
			KEY_NOTES="$KEY_NOTES; $s: ключ работает ($DELAY мс)"
		elif [ "$new" = "new" ] || [ "$new" = "dead" ]; then
			KEY_NOTES="$KEY_NOTES; $s: ключ не отвечает ($DELAY_ERR)"
		else
			restore_key "$s"
			KEY_ROLLED=1
			KEY_NOTES="$KEY_NOTES; $s: новый ключ не заработал ($DELAY_ERR), вернул прежний"
		fi
	done < "$RUN_DIR/changed_keys"
	rm -rf "$RUN_DIR/changed_keys" "$RUN_DIR/rollback"
	[ "$KEY_ROLLED" = 1 ] && podkop_apply
	return 0
}

# Полный набор настроек с сайта: секции (создать/изменить), удаление, порядок, DNS.
# Секции, которых нет ни в списке, ни в удалении, не трогаются.
t_apply_config() {
	id=$1
	errors=""
	KEY_NOTES=""
	rm -rf "$RUN_DIR/changed_keys" "$RUN_DIR/rollback" "$RUN_DIR/keep"
	for s in $(task_field 'sections[*].key_from' | sort -u); do
		valid_name "$s" && is_section "$s" && key_stash "$s"
	done

	# --- DNS ---
	v=$(task_field settings.dns_type)
	if [ -n "$v" ]; then
		case "$v" in
			doh|dot|udp) uci set "podkop.settings.dns_type=$v" ;;
			*) errors="$errors; тип DNS «$v» не поддерживается" ;;
		esac
	fi
	for k in dns_server bootstrap_dns_server; do
		v=$(task_field "settings.$k")
		[ -n "$v" ] || continue
		case "$v" in
			*[!A-Za-z0-9.:/_-]*) errors="$errors; недопустимое значение $k" ;;
			*) uci set "podkop.settings.$k=$v" ;;
		esac
	done

	# --- Удаление ---
	for s in $(task_field 'delete[*]'); do
		if is_section "$s"; then
			uci delete "podkop.$s"
			rm -f "$SUB_DIR/$s".* "$STRICT_DIR/$s" "$IP_DIR/$s".*
		else
			errors="$errors; нет секции $s для удаления"
		fi
	done

	# --- Переименование секций (до остальных изменений: дальше секция уже под новым именем) ---
	# Не удалось переименовать — эту секцию дальше не трогаем (иначе создалась бы новая с этим именем)
	RENAME_FAILED=" "
	SEC_IDX=0
	for name in $(task_field 'sections[*].name'); do
		old=$(sec_field rename_from)
		if [ -n "$old" ] && [ "$old" != "$name" ]; then
			if ! valid_name "$name" || [ "$name" = "settings" ]; then
				errors="$errors; недопустимое новое имя секции $name"
				RENAME_FAILED="$RENAME_FAILED$name "
			elif ! is_section "$old"; then
				errors="$errors; нет секции $old для переименования"
				RENAME_FAILED="$RENAME_FAILED$name "
			elif is_section "$name"; then
				errors="$errors; секция $name уже есть, $old не переименована"
				RENAME_FAILED="$RENAME_FAILED$name "
			else
				section_rename "$old" "$name"
			fi
		fi
		SEC_IDX=$((SEC_IDX + 1))
	done

	# --- Секции ---
	SEC_IDX=0
	for name in $(task_field 'sections[*].name'); do
		case "$RENAME_FAILED" in
			*" $name "*)
				SEC_IDX=$((SEC_IDX + 1))
				continue
				;;
		esac
		ct=$(sec_field connection_type)
		key=$(sec_field key)
		ob=$(sec_field outbound)
		if ! valid_name "$name" || [ "$name" = "settings" ]; then
			errors="$errors; недопустимое имя секции $name"
			SEC_IDX=$((SEC_IDX + 1))
			continue
		fi
		if [ -n "$key" ] && ! valid_key "$key"; then
			errors="$errors; $name: ключ не похож на ссылку прокси"
			key=""
		fi
		if [ -n "$ob" ] && ! valid_outbound "$name" "$ob"; then
			errors="$errors; $name: неверная настройка цепочки"
			ob=""
		fi

		NEW_SECTION=""
		vif=$(sec_field interface)
		if [ -n "$vif" ] && ! valid_iface "$vif"; then
			errors="$errors; $name: недопустимое имя VPN-интерфейса"
			vif=""
		fi

		kf=$(sec_field key_from)
		if [ -n "$kf" ]; then
			if ! valid_name "$kf" || [ ! -d "$RUN_DIR/keep/$kf" ] || [ "$ct" != proxy ]; then
				errors="$errors; $name: нет секции $kf, из которой взять ключ"
				SEC_IDX=$((SEC_IDX + 1))
				continue
			fi
			key=""
			ob=""
			kf_mark=""
			if ! is_section "$name"; then
				uci set "podkop.$name=section"
				uci set "podkop.$name.enable_udp_over_tcp=0"
				uci set "podkop.$name.mixed_proxy_enabled=0"
				uci set "podkop.$name.resolve_real_ip_for_routing=0"
				NEW_SECTION=$name
				kf_mark=new
			fi
			# Серверы подписки проверяет автовыбор, а одиночный ключ проверим после перезапуска podkop
			[ -s "$RUN_DIR/keep/$kf/sub/url" ] || snapshot_key "$name" "$kf_mark"
			key_take "$name" "$kf"
			uci set "podkop.$name.connection_type=proxy"
		fi

		if ! is_section "$name"; then
			case "$ct" in
				proxy)
					if [ -z "$key" ] && [ -z "$ob" ] && [ "$(sec_field sub_on)" != "true" ]; then
						errors="$errors; $name: для новой секции через прокси нужен ключ или подписка"
						SEC_IDX=$((SEC_IDX + 1))
						continue
					fi
					;;
				vpn)
					if [ -z "$vif" ]; then
						errors="$errors; $name: для секции через VPN нужен интерфейс"
						SEC_IDX=$((SEC_IDX + 1))
						continue
					fi
					;;
				exclusion|block) ;;
				*)
					errors="$errors; $name: неизвестный тип «$ct»"
					SEC_IDX=$((SEC_IDX + 1))
					continue
					;;
			esac
			uci set "podkop.$name=section"
			uci set "podkop.$name.connection_type=$ct"
			NEW_SECTION=$name
			if [ "$ct" = "proxy" ]; then
				[ -n "$key$ob" ] && snapshot_key "$name" new
				if [ -n "$ob" ]; then
					set_outbound "$name" "$ob"
				elif [ -z "$key" ]; then
					uci set "podkop.$name.proxy_config_type=urltest"
				else
					uci set "podkop.$name.proxy_config_type=url"
					uci set "podkop.$name.proxy_string=$key"
				fi
				uci set "podkop.$name.enable_udp_over_tcp=0"
				uci set "podkop.$name.mixed_proxy_enabled=0"
				uci set "podkop.$name.resolve_real_ip_for_routing=0"
			fi
		else
			cur_ct=$(opt "$name" connection_type)
			if [ -n "$ct" ] && [ "$ct" != "$cur_ct" ]; then
				case "$ct" in
					exclusion|block) uci set "podkop.$name.connection_type=$ct" ;;
					vpn)
						if [ -n "$vif" ] || [ -n "$(opt "$name" interface)" ]; then
							uci set "podkop.$name.connection_type=vpn"
						else
							errors="$errors; $name: чтобы пустить через VPN, нужен интерфейс"
						fi
						;;
					proxy)
						if [ -n "$key$ob" ] || [ "$(sec_field sub_on)" = "true" ] || [ -n "$(opt "$name" proxy_string)$(opt "$name" outbound_json)" ]; then
							uci set "podkop.$name.connection_type=proxy"
							[ -n "$(opt "$name" proxy_config_type)" ] || uci set "podkop.$name.proxy_config_type=url"
						else
							errors="$errors; $name: чтобы пустить через прокси, нужен ключ"
						fi
						;;
				esac
			fi
			if [ -n "$ob" ]; then
				snapshot_key "$name"
				set_outbound "$name" "$ob"
			elif [ -n "$key" ]; then
				if [ "$(opt "$name" proxy_config_type)" != "url" ] || [ "$(opt "$name" proxy_string)" != "$key" ]; then
					snapshot_key "$name"
					uci set "podkop.$name.proxy_config_type=url"
					uci set "podkop.$name.proxy_string=$key"
					uci -q delete "podkop.$name.outbound_json"
				fi
			elif [ "$(sec_field set_detour)" = "true" ]; then
				old=${kf:-$(sec_field rename_from)}
				case "$(opt "$name" proxy_config_type)" in
					outbound) [ -n "$kf" ] || snapshot_key "$name" ;;
					url)
						# snapshot_key проверяет, работает ли секция; под новым именем podkop её ещё не знает
						if [ -n "$kf" ]; then :; elif [ -n "$old" ]; then snapshot_key "$name" dead; else snapshot_key "$name"; fi
						key_to_outbound "$name" "${old:-$name}"
						;;
				esac
				if [ "$(opt "$name" proxy_config_type)" = "outbound" ]; then
					set_detour "$name" "$(sec_field detour)" || errors="$errors; $name: не удалось поменять «через что», измените в LuCI"
				else
					errors="$errors; $name: чтобы пустить через другую секцию, вставьте её ключ ещё раз"
				fi
			fi
		fi

		# Источник ключей — подписка: ссылку храним только на роутере, ключи берём из неё
		su=$(sec_field sub_url)
		if [ "$(sec_field sub_off)" = "true" ] && [ -f "$SUB_DIR/$name.url" ]; then
			# Новый ключ не заработает — вернём и подписку
			if [ -d "$RUN_DIR/rollback" ]; then
				mkdir -p "$RUN_DIR/rollback/sub"
				cp -p "$SUB_DIR/$name".* "$RUN_DIR/rollback/sub/"
			fi
			rm -f "$SUB_DIR/$name".*
		fi
		if [ "$(sec_field sub_on)" = "true" ]; then
			mkdir -p "$SUB_DIR"
			chmod 700 "$SUB_DIR"
			# Свежий список нужен, только если поменялась ссылка или исключения; выбор стран и
			# закрепление применяются к уже скачанному — подписку лишний раз не дёргаем
			sf="$SUB_DIR/$name"
			sub_need=0
			# У новой секции не должно остаться выбора от прежней с тем же именем (sing-box помнит его в кэше)
			[ "$NEW_SECTION" = "$name" ] && : > "$RUN_DIR/sub_$name.reselect"
			[ -s "$sf.links" ] || sub_need=1
			if [ -n "$su" ]; then
				# По http:// список серверов можно подменить в пути. Прежнюю ссылку не ломаем, новую такую не берём
				[ "$su" = "$(cat "$sf.url" 2>/dev/null)" ] && su_same=1 || su_same=0
				case "$su_same$su" in
					1*|0https://?*)
						[ "$su_same" = 1 ] || sub_need=1
						(umask 077; printf '%s' "$su" > "$sf.url")
						;;
					*) errors="$errors; $name: ссылка подписки должна начинаться с https://" ;;
				esac
			fi
			sub_opt_set "$sf.exclude" "$(sec_field sub_exclude | sub_clean)" && sub_need=1
			sub_opt_set "$sf.proto" "$(sec_field sub_proto_off | tr -cd 'a-z0-9,')" && sub_need=1
			sub_opt_set "$sf.only" "$(sec_field sub_only | sub_clean)" && rm -f "$sf.fb"
			v=$(sec_field sub_fallback)
			[ "$v" = "strict" ] || v=any
			sub_opt_set "$sf.fallback" "$v"
			[ "$v" = "strict" ] && rm -f "$sf.fb"
			v=$(sec_field sub_policy)
			case "$v" in 1h|2h|3h|6h|24h|dead|off) ;; *) v=6h ;; esac
			sub_opt_set "$sf.policy" "$v"
			v=$(sec_field sub_switch)
			case "$v" in
				fast|calm|rare|sticky) ;;
				*) if [ "$(sec_field sub_sticky)" = "true" ]; then v=sticky; else v=calm; fi ;;
			esac
			sub_opt_set "$sf.switch" "$v"
			v2=$(sec_field sub_slow)
			case "$v2" in
				1000|2000|3000|5000|off) ;;
				*) v2=2000 ;;
			esac
			sub_opt_set "$sf.slow" "$v2"
			if [ "$v" = sticky ]; then
				sub_opt_set "$sf.sticky" 1
			else
				sub_opt_set "$sf.sticky" ""
			fi
			v=$(sec_field sub_pin)
			if [ -z "$v" ]; then
				rm -f "$sf.pin"
			elif [ "$v" != "$(sed 's/|.*//' "$sf.pin" 2>/dev/null)" ]; then
				pin_name=$(sub_name_of "$name" "$v")
				if grep -qF "$v|" "$sf.names" 2>/dev/null; then
					sub_opt_set "$sf.pin" "$v|$pin_name"
				else
					errors="$errors; $name: сервера $v нет в подписке, закрепление не изменено"
				fi
			fi
			if [ -f "$sf.pin" ]; then
				rm -f "$sf.fb"
				[ -f "$sf.pick" ] && sub_drop_pick "$name"
			fi
			if [ -s "$sf.url" ]; then
				SUB_CHANGED=0
				if [ "$sub_need" = 0 ]; then
					rm -f "$sf.err"
					sub_apply_list "$name"
					KEY_NOTES="$KEY_NOTES; $name: серверов в работе: $(uci -q get "podkop.$name.urltest_proxy_links" | wc -w)"
				elif sub_refresh "$name"; then
					set -- $(cat "$sf.stat")
					KEY_NOTES="$KEY_NOTES; $name: из подписки подходят: $2 из $1, в работе: $(uci -q get "podkop.$name.urltest_proxy_links" | wc -w)"
				else
					errors="$errors; $name: $SUB_ERR"
					if [ "$NEW_SECTION" = "$name" ] && [ -z "$(uci -q get "podkop.$name.urltest_proxy_links")" ]; then
						uci delete "podkop.$name"
						rm -f "$sf".*
						errors="$errors (секция $name не создана)"
						SEC_IDX=$((SEC_IDX + 1))
						continue
					fi
				fi
			fi
		fi
		# VPN: интерфейс и (по желанию) отдельный DNS для доменов этой секции
		if [ "$(opt "$name" connection_type)" = "vpn" ]; then
			[ -n "$vif" ] && uci set "podkop.$name.interface=$vif"
			if [ "$(sec_field dr_enabled)" = "true" ]; then
				drt=$(sec_field dr_type)
				drs=$(sec_field dr_server)
				case "$drt" in doh|dot|udp) ;; *) drt=doh ;; esac
				case "$drs" in ''|*[!A-Za-z0-9.:/_-]*) drs=1.1.1.1 ;; esac
				uci set "podkop.$name.domain_resolver_enabled=1"
				uci set "podkop.$name.domain_resolver_dns_type=$drt"
				uci set "podkop.$name.domain_resolver_dns_server=$drs"
			else
				uci set "podkop.$name.domain_resolver_enabled=0"
			fi
		fi

		# «Никогда напрямую» (поле есть только у сайта с этой настройкой)
		case "$(sec_field strict)" in
			true) mkdir -p "$STRICT_DIR"; : > "$STRICT_DIR/$name" ;;
			false) rm -f "$STRICT_DIR/$name" ;;
		esac

		# Списки: сервер присылает их целиком
		list=""
		for d in $(sec_field 'domains[*]'); do
			d=${d#\*}
			d=${d#.}
			if valid_domain "$d"; then
				list="$list
$d"
			else
				errors="$errors; $name: «$d» не похоже на домен"
			fi
		done
		set_text_list "$name" user_domain_list_type user_domains_text "$(printf '%s\n' "$list" | sed '/^$/d')"

		list=""
		for d in $(sec_field 'subnets[*]'); do
			if valid_subnet "$d"; then
				list="$list
$d"
			else
				errors="$errors; $name: «$d» не похоже на подсеть"
			fi
		done
		set_text_list "$name" user_subnet_list_type user_subnets_text "$(printf '%s\n' "$list" | sed '/^$/d')"

		# Устройства, у которых через секцию идёт весь трафик (поле есть только у сайта с этой настройкой)
		if [ "$(sec_field devices_set)" = "true" ]; then
			uci -q delete "podkop.$name.fully_routed_ips"
			for d in $(sec_field 'devices[*]'); do
				if valid_device "$d"; then
					uci add_list "podkop.$name.fully_routed_ips=$d"
				else
					errors="$errors; $name: «$d» не похоже на адрес устройства"
				fi
			done
		fi

		uci -q delete "podkop.$name.community_lists"
		for l in $(sec_field 'community[*]'); do
			case "$l" in
				''|*[!a-z0-9_]*) ;;
				*) uci add_list "podkop.$name.community_lists=$l" ;;
			esac
		done

		uci -q delete "podkop.$name.remote_domain_lists"
		for u in $(sec_field 'remote[*]'); do
			if valid_url "$u"; then
				uci add_list "podkop.$name.remote_domain_lists=$u"
			else
				errors="$errors; $name: недопустимая ссылка на список"
			fi
		done

		SEC_IDX=$((SEC_IDX + 1))
	done

	rm -rf "$RUN_DIR/keep"

	# --- Скачивание списков через прокси/VPN (поле есть только у сайта с этой настройкой) ---
	v=$(task_field settings.dl_proxy)
	if [ "$v" = 1 ]; then
		v=$(task_field settings.dl_proxy_section)
		if is_section "$v" && case "$(opt "$v" connection_type)" in proxy|vpn) true ;; *) false ;; esac; then
			# Временно выключено агентом после сбоя — включится само через 6 часов работы
			[ -f "$DL_AUTO_OFF" ] || uci set podkop.settings.download_lists_via_proxy=1
			uci set "podkop.settings.download_lists_via_proxy_section=$v"
		else
			errors="$errors; скачивание списков: секции $v нет или она не через прокси/VPN, настройка не изменена"
		fi
	elif [ "$v" = 0 ]; then
		rm -f "$DL_AUTO_OFF"
		uci set podkop.settings.download_lists_via_proxy=0
	fi
	# Как часто podkop обновляет списки (значения — как в LuCI podkop)
	v=$(task_field settings.update_interval)
	case "$v" in
		'') ;;
		1h|3h|12h|1d|3d) uci set "podkop.settings.update_interval=$v" ;;
		*) errors="$errors; частота обновления списков «$v» не поддерживается" ;;
	esac

	# --- Порядок секций (важен: домен из двух секций обработает первая) ---
	uci -q reorder podkop.settings=0
	pos=1
	ord=$(task_field 'order[*]')
	for name in ${ord:-$(task_field 'sections[*].name')}; do
		if is_section "$name"; then
			uci reorder "podkop.$name=$pos"
			pos=$((pos + 1))
		fi
	done

	SUB_NOTES=$KEY_NOTES
	podkop_apply
	check_changed_keys
	KEY_NOTES="$SUB_NOTES$KEY_NOTES"

	if [ -n "$errors" ]; then
		add_result "$id" false "применено частично${KEY_NOTES}; ошибки${errors}"
	elif [ "$KEY_ROLLED" = 1 ]; then
		add_result "$id" false "настройки применены${KEY_NOTES}"
	else
		add_result "$id" true "настройки применены${KEY_NOTES}"
	fi
}

t_delete_section() {
	id=$1
	s=$(task_field section)
	if ! is_section "$s"; then
		add_result "$id" false "на роутере нет секции $s"
		return
	fi
	uci delete "podkop.$s"
	rm -f "$SUB_DIR/$s".* "$STRICT_DIR/$s" "$IP_DIR/$s".*
	podkop_apply_later
	add_result "$id" true "секция $s удалена"
}

# Разбор подписок для отчёта: что отдаёт провайдер (как обычный клиент и как приложение), какие серверы
# подходят и почему отброшены, что сейчас стоит в podkop. Без ключей: только адреса, типы и названия серверов.
sub_link_line() { # ссылка → «тип | адрес | транспорт/шифрование | название | итог»
	sl_n=""
	case "$1" in *\#*) sl_n=$(urldecode "${1#*#}") ;; esac
	sl_why=$(link_unsupported "$1")
	[ -z "$sl_why" ] && words_match "$sl_n" "$2" && sl_why="исключён по названию"
	printf '  %-9s | %-28s | %-14s | %s | %s\n' "${1%%://*}" "$(host_of "$1")" \
		"$(link_param "$1" type)/$(link_param "$1" security)" "$sl_n" "${sl_why:-ПОДХОДИТ}"
}

sub_diag() {
	sb_engine && SB_XHTTP=1 || SB_XHTTP=0
	echo "движок: $(sing-box version 2>/dev/null | head -n 1)$([ "$SB_XHTTP" = 1 ] && echo ' (podkop-engine: xhttp и новый REALITY есть)' || echo ' (обычный sing-box: без xhttp и без REALITY xray-core 26.9+)')"
	for sd_u in "$SUB_DIR"/*.url; do
		[ -f "$sd_u" ] || continue
		sd_s=$(basename "$sd_u" .url)
		sd_f="$SUB_DIR/$sd_s"
		sd_url=$(cat "$sd_u")
		sd_ex=$(cat "$sd_f.exclude" 2>/dev/null)
		echo
		echo "----- секция $sd_s"
		echo "адрес подписки: $(printf '%s' "$sd_url" | sed -E 's#^(https?://[^/]+).*#\1/…#') (путь с токеном скрыт)"
		echo "исключить: ${sd_ex:--} · только страны: $(cat "$sd_f.only" 2>/dev/null || echo -) · закреплён: $(cat "$sd_f.pin" 2>/dev/null || echo -) · вручную: $(cat "$sd_f.pick" 2>/dev/null || echo -) · в карантине: $(awk -F'|' -v t="$(date +%s)" '$2 > t { n++ } END { print n + 0 }' "$RUN_DIR/sub_$sd_s.quar" 2>/dev/null || echo 0) · держит агент: $([ -f "$RUN_DIR/sub_$sd_s.hold" ] && echo да || echo нет)"
		echo "обновлять: $(cat "$sd_f.policy" 2>/dev/null || echo 6h) · запасные страны сейчас: $([ -f "$sd_f.fb" ] && echo да || echo нет) · держаться за сервер: $([ -f "$sd_f.sticky" ] && echo да || echo нет) · последний рабочий: $(cat "$sd_f.good" 2>/dev/null || echo -)"
		sd_st=$(cat "$sd_f.stat" 2>/dev/null)
		set -- $sd_st
		echo "последнее обновление: ${3:+$(date -d "@$3" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$3")} · всего ${1:-?}, подходят ${2:-?} · ошибка: $(cat "$sd_f.err" 2>/dev/null || echo нет)"
		echo "проверка подписки (этим агентом) была: $(date -d "@$(cat "$RUN_DIR/sub_$sd_s.ts" 2>/dev/null || echo 0)" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
		for sd_mode in plain app; do
			sd_raw="$RUN_DIR/diag.raw"
			sd_hdr="$RUN_DIR/diag.hdr"
			if [ "$sd_mode" = plain ]; then
				sd_code=$(curl -sSL -m 30 -D "$sd_hdr" -o "$sd_raw" -w '%{http_code}' "$sd_url" 2>&1)
			else
				sd_code=$(curl -sSL -m 30 -D "$sd_hdr" -A "$SUB_UA" -H "x-hwid: $(sub_hwid)" -H "x-device-os: Android" -H "x-ver-os: 14" \
					-H "x-device-model: $(sub_model)" -o "$sd_raw" -w '%{http_code}' "$sd_url" 2>&1)
			fi
			echo
			echo "  [$([ "$sd_mode" = plain ] && echo 'как обычный клиент' || echo "как приложение: $SUB_UA, Android $(sub_model)")] HTTP $sd_code, $( { wc -c < "$sd_raw"; } 2>/dev/null || echo 0) байт"
			grep -iE '^(content-type|subscription-userinfo|profile-update-interval|profile-title|announce|support-url):' "$sd_hdr" 2>/dev/null | tr -d '\r' | \
				while IFS= read -r sd_h; do
					case "$sd_h" in
						*': base64:'*) printf '    %s: %s\n' "${sd_h%%:*}" "$(printf '%s' "${sd_h#*base64:}" | base64 -d 2>/dev/null | tr '\n' ' ')" ;;
						*) printf '    %s\n' "$sd_h" ;;
					esac
				done
			if grep -qi '<html' "$sd_raw" 2>/dev/null; then
				echo "    в ответе HTML-страница вместо списка ключей"
				sd_list=""
			elif grep -qE '^[a-z0-9]+://' "$sd_raw" 2>/dev/null; then
				echo "    формат: ссылки текстом"
				sd_list=$(tr -d '\r' < "$sd_raw" | grep -E '^[a-z0-9]+://')
			elif base64 -d "$sd_raw" 2>/dev/null | grep -qE '^[a-z0-9]+://'; then
				echo "    формат: base64"
				sd_list=$(base64 -d "$sd_raw" 2>/dev/null | tr -d '\r' | grep -E '^[a-z0-9]+://')
			else
				echo "    формат не распознан, начало ответа (без ключей): $(head -c 120 "$sd_raw" 2>/dev/null | tr -d '\r\n' | sed -E 's#://[^@ ]*@#://СКРЫТО@#g')"
				sd_list=""
			fi
			if [ -n "$sd_list" ]; then
				echo "    серверов: $(printf '%s\n' "$sd_list" | grep -c .): $(printf '%s\n' "$sd_list" | sed 's#://.*##' | sort | uniq -c | awk '{printf "%s %s; ", $2, $1}')"
				printf '%s\n' "$sd_list" | while IFS= read -r sd_l; do sub_link_line "$sd_l" "$sd_ex"; done
			fi
			rm -f "$sd_raw" "$sd_hdr"
		done
		echo
		if sub_proxy_up "$sd_s"; then
			sd_code=$(curl -sSL -m 30 -x "socks5h://127.0.0.1:$SUBPX_PORT" -A "$SUB_UA" -H "x-hwid: $(sub_hwid)" -H "x-device-os: Android" -H "x-ver-os: 14" -H "x-device-model: $(sub_model)" -o "$RUN_DIR/diag.raw" -w "%{http_code}" "$sd_url" 2>&1)
			echo "  [через текущий сервер секции, как приложение] HTTP $sd_code, $( { wc -c < "$RUN_DIR/diag.raw"; } 2>/dev/null || echo 0) байт"
			sub_proxy_down
			rm -f "$RUN_DIR/diag.raw"
		else
			echo "  [через текущий сервер секции] не проверено: sing-box не запущен или мало памяти"
		fi
		echo
		echo "  Сейчас в podkop ($(opt "$sd_s" proxy_config_type)): $(uci -q get "podkop.$sd_s.urltest_proxy_links" | tr ' ' '\n' | grep -c .) серверов"
		uci -q get "podkop.$sd_s.urltest_proxy_links" | tr ' ' '\n' | grep . | while IFS= read -r sd_l; do
			sd_n=""
			case "$sd_l" in *\#*) sd_n=$(urldecode "${sd_l#*#}") ;; esac
			echo "    ${sd_l%%://*} | $(host_of "$sd_l") | $sd_n"
		done
		echo "  Серверы группы в sing-box: $(sub_members "$sd_s" | wc -l)"
	done
}

# В журнале движка бывают адреса сайтов, с которыми не удалось соединиться. В отчёт они не попадают
hide_visited() {
	awk 'match($0, /(sing-box|tim-core)[^:]*: /) {
		a = substr($0, 1, RSTART + RLENGTH - 1); b = substr($0, RSTART + RLENGTH)
		gsub(/([A-Za-z0-9_-]+[.])+[A-Za-z][A-Za-z0-9-]+/, "АДРЕС", b)
		gsub(/[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+/, "АДРЕС", b)
		gsub(/[0-9a-fA-F]*:[0-9a-fA-F]*:[0-9a-fA-F:]+/, "АДРЕС", b)
		print a b; next
	} { print }'
}

# Текст отчёта. Посмотреть его до отправки: tim-agent report
report_text() {
	{
		echo "===== $NAME $VERSION · отчёт от $(date '+%Y-%m-%d %H:%M:%S')"
		echo
		if [ -x /usr/bin/inet-watchdog ]; then
			/usr/bin/inet-watchdog report
		else
			echo "(сторож inet-watchdog не установлен)"
			free
		fi
		echo
		echo "===== Секции podkop (ключи скрыты)"
		watch_podkop | sed 's/^=//; s/^\*\([^\t]*\)\t.*/\1=СКРЫТО/' | tr '\001' ' '
		echo
		echo "===== Входы на роутер (журнал роутера)"
		logread 2>/dev/null | grep -E 'luci: (accepted|failed) login|auth succeeded for|Bad password attempt|login\[[0-9]+\]: (root login|invalid password)' | tail -n 40
		echo
		echo "===== Подписки (без ключей)"
		[ -d "$SUB_DIR" ] && sub_diag || echo "подписок нет"
		echo
		echo "===== Журнал podkop / sing-box / агента"
		logread 2>/dev/null | grep -iE "podkop|sing-box|$NAME" | tail -n 200
	} 2>&1 | hide_visited
}

t_report() {
	id=$1
	f="$RUN_DIR/report.txt"
	report_text > "$f"
	sent_keep report < "$f"
	sent_note "по запросу с сайта отправлен отчёт, $(wc -c < "$f") байт"
	# Сжатым: фильтр хостинга иногда отвергает текст отчёта как «небезопасный запрос» (HTTP 415), сжатый он пропускает
	rp_a=""
	if gzip -c "$f" > "$f.gz" 2>/dev/null && [ -s "$f.gz" ]; then
		rp_a=$(server_curl -s -m 60 -w ' HTTP %{http_code}, сжатый, отправлено %{size_upload} байт за %{time_total} с' -X POST -H "X-Token: $TOKEN" -H 'Content-Type: application/octet-stream' --data-binary "@$f.gz" "$SERVER/api.php?a=upload&task=$id&gz=1")
	fi
	case "$rp_a" in
		*'"ok":true'*) ;;
		*) rp_a=$(server_curl -s -m 60 -w ' HTTP %{http_code}, отправлено %{size_upload} из '"$(wc -c < "$f")"' байт за %{time_total} с' -X POST -H "X-Token: $TOKEN" --data-binary "@$f" "$SERVER/api.php?a=upload&task=$id") ;;
	esac
	case "$rp_a" in
		*'"ok":true'*) add_result "$id" true "отчёт отправлен" ;;
		*)
			# Большой отчёт не прошёл (плохой канал) — отправляем самое важное: сбой ядра и историю сторожа
			{
				echo "===== Короткий отчёт: полный не отправился ($rp_a)"
				echo "uptime: $(uptime)"
				echo "===== Последний сбой ядра"
				tail -n 45 /etc/inet-watchdog/crash.log 2>/dev/null
				echo "===== История сторожа"
				grep -E '^20' /etc/inet-watchdog/history.log 2>/dev/null | tail -n 30
			} > "$f.s"
			{ echo "(полный отчёт не принят сайтом, следом отправлен короткий)"; cat "$f.s"; echo; echo "(полный отчёт:)"; cat "$f"; } | sent_keep report
			if server_curl -s -m 60 -X POST -H "X-Token: $TOKEN" --data-binary "@$f.s" "$SERVER/api.php?a=upload&task=$id" | grep -q '"ok":true'; then
				add_result "$id" true "отправлен короткий отчёт: полный не прошёл ($rp_a)"
			else
				add_result "$id" false "не удалось отправить отчёт ($rp_a)"
			fi
			;;
	esac
	rm -f "$f" "$f.s" "$f.gz"
}

# Обновление скриптов. Сайт выбирает только ветку main или тег. Файлы ставятся, если их контрольные суммы
# есть в SHA256SUMS, а сам список подписан ключом выпусков (RELEASE_KEY). Поэтому ни сайт, ни GitHub, ни
# прокси по дороге подменить скрипты не могут. Выпуск старее установленного не принимаем.
update_get() { # версия имя файл
	curl -4 -sfL -m 90 -o "$3" "$REPO_RAW/$1/router/$2" || curl -sfL -m 90 -o "$3" "$REPO_RAW/$1/router/$2" ||
		{ [ "$1" = main ] && curl -sfL -m 90 -o "$3" "$SERVER/dl.php?f=$2"; }
}

release_num() { # SHA256SUMS → номер выпуска
	sed -n '1s/^# release \([0-9]\{14\}\)$/\1/p' "$1" 2>/dev/null
}

release_check() { # папка: подпись списка сумм
	printf 'untrusted comment: tim-routers\n%s\n' "$RELEASE_KEY" > "$1/key"
	usign -V -q -m "$1/SHA256SUMS" -x "$1/SHA256SUMS.sig" -p "$1/key" 2>/dev/null && [ -n "$(release_num "$1/SHA256SUMS")" ]
}

file_check() { # папка имя: сумма файла из подписанного списка
	fc_want=$(awk -v f="$2" '$2 == f { print $1 }' "$1/SHA256SUMS")
	[ -n "$fc_want" ] && [ "$fc_want" = "$(sha256sum < "$1/$2" | cut -d' ' -f1)" ]
}

t_update() {
	id=$1
	ref=$(task_field ref)
	if [ "$ref" != main ] && ! printf '%s' "$ref" | grep -qE '^v[0-9]+([.][0-9]+){1,2}$'; then
		add_result "$id" false "недопустимая версия: $ref. Можно main или тег вида v2.26"
		return
	fi
	if ! command -v usign >/dev/null 2>&1; then
		add_result "$id" false "на роутере нет usign, проверить подпись нечем, обновление отменено. Установите пакет usign"
		return
	fi
	d="$RUN_DIR/update"
	rm -rf "$d"
	mkdir -p "$d"
	for f in SHA256SUMS SHA256SUMS.sig tim-agent.sh inet-watchdog.sh; do
		if ! update_get "$ref" "$f" "$d/$f"; then
			add_result "$id" false "не удалось скачать $f версии $ref"
			return
		fi
	done
	if ! release_check "$d"; then
		add_result "$id" false "подпись выпуска $ref не подходит, обновление отменено. Если выпуск вышел только что, повторите через 10 минут"
		return
	fi
	new_rel=$(release_num "$d/SHA256SUMS")
	# awk: на 32-битных роутерах test таких длинных чисел может не понять
	if ! awk -v n="$new_rel" -v o="$(cat "$CONF_DIR/release" 2>/dev/null || echo 0)" 'BEGIN { exit n + 0 < o + 0 }'; then
		add_result "$id" false "выпуск $ref старее установленного, обновление отменено"
		return
	fi
	for f in tim-agent.sh inet-watchdog.sh; do
		if ! file_check "$d" "$f"; then
			add_result "$id" false "$f не совпадает с подписанной суммой, обновление отменено. Если выпуск вышел только что, повторите через 10 минут"
			return
		fi
		if ! head -n 1 "$d/$f" | grep -q '^#!/bin/sh' || ! sh -n "$d/$f"; then
			add_result "$id" false "$f версии $ref повреждён, обновление отменено"
			return
		fi
	done
	new_ver=$(sed -n 's/^VERSION="\(.*\)"$/\1/p' "$d/tim-agent.sh" | head -n 1)

	sh "$d/inet-watchdog.sh" install >/dev/null 2>&1

	cp "$BIN" "$BIN.prev" 2>/dev/null
	if ! sh "$d/tim-agent.sh" install-files >/dev/null 2>&1; then
		add_result "$id" false "не удалось установить агент $ref"
		return
	fi
	echo "$new_rel" > "$CONF_DIR/release"
	add_result "$id" true "скрипты обновлены до $ref (агент $new_ver)"
	# Текущий процесс завершится после отправки результата, procd запустит новую версию
	RESTART_FOR_UPDATE=1
}

# Обновить список серверов подписки сейчас (кнопка на сайте)
t_refresh_subscription() {
	id=$1
	s=$(task_field section)
	if ! is_section "$s" || [ ! -s "$SUB_DIR/$s.url" ]; then
		add_result "$id" false "у секции $s нет подписки"
		return
	fi
	SUB_CHANGED=0
	if sub_refresh "$s"; then
		set -- $(cat "$SUB_DIR/$s.stat")
		rs_note=""
		[ "${SUB_ADDED:-0}" -gt 0 ] && rs_note="новых серверов: $SUB_ADDED"
		[ "${SUB_GONE:-0}" -gt 0 ] && rs_note="$rs_note${rs_note:+, }пропало: $SUB_GONE"
		[ "$SUB_VIA" = proxy ] && rs_note="$rs_note${rs_note:+; }скачано через сервер секции: напрямую адрес подписки недоступен (похоже, блокирует провайдер интернета)"
		rs_skip=$(grep -c . "$SUB_DIR/$s.skipped" 2>/dev/null)
		[ "${rs_skip:-0}" -gt 0 ] && rs_note="$rs_note${rs_note:+; }не подошли $rs_skip (причины в списке серверов на сайте)"
		if [ "$SUB_CHANGED" = 1 ]; then
			uci commit podkop
			podkop_apply
			add_result "$id" true "список серверов обновлён: работают $2 из $1${rs_note:+; $rs_note}"
		else
			add_result "$id" true "подписка скачана заново, состав серверов тот же: работают $2 из $1${rs_note:+; $rs_note}"
		fi
	else
		add_result "$id" false "$SUB_ERR"
	fi
}

# «Переключись на этот сервер прямо сейчас» — без перезапуска podkop и без переподключения устройств.
# Выбор держится, пока сервер отвечает; server=auto возвращает автовыбор.
t_sub_switch() {
	id=$1
	s=$(task_field section)
	target=$(task_field server)
	if ! is_section "$s" || [ ! -s "$SUB_DIR/$s.url" ]; then
		add_result "$id" false "у секции $s нет подписки"
		return
	fi
	if [ -f "$SUB_DIR/$s.pin" ]; then
		add_result "$id" false "в секции $s сервер закреплён, сначала снимите закрепление"
		return
	fi
	clash_api_addr
	if [ -z "$CLASH_ADDR" ] || ! pidof sing-box >/dev/null; then
		add_result "$id" false "podkop не запущен, переключиться нельзя"
		return
	fi
	rm -f "$RUN_DIR/sub_$s.hold"
	if [ "$target" = "auto" ]; then
		rm -f "$SUB_DIR/$s.pick" "$RUN_DIR/sub_$s.quar"
		if sub_select "$s" "$s-urltest-out"; then
			sub_close_conns
			add_result "$id" true "$s: снова автовыбор самого быстрого сервера"
		else
			add_result "$id" false "$s: sing-box не принял переключение"
		fi
		return
	fi
	tag=$(sub_members "$s" | awk -F'|' -v h="$target" '$2 == h { print $1; exit }')
	if [ -z "$tag" ]; then
		add_result "$id" false "$s: сервер $target сейчас не в работе (другая страна или уже нет в подписке)"
		return
	fi
	if ! sub_select "$s" "$tag"; then
		add_result "$id" false "$s: sing-box не принял переключение"
		return
	fi
	section_delay "$s" 2
	if [ -z "$DELAY" ]; then
		rm -f "$SUB_DIR/$s.pick"
		sub_select "$s" "$s-urltest-out"
		add_result "$id" false "$s: сервер «$(sub_name_of "$s" "$target")» не отвечает, остался автовыбор"
		return
	fi
	printf '%s' "$target" > "$SUB_DIR/$s.pick"
	sub_close_conns
	add_result "$id" true "$s: работает через «$(sub_name_of "$s" "$target")», $DELAY мс"
}

# Обновление podkop официальным установщиком или скриптом зеркала podkop (адреса зашиты в агенте,
# сервер их не выбирает). На любые вопросы отвечаем «нет»: так установщик никогда не сбросит настройки
# podkop (это он предлагает для версий < 0.7) и не удалит конфликтующие пакеты — просто остановится.
# engine=1 — перейти на движок podkop-engine (новые REALITY-серверы и xhttp).
t_update_podkop() {
	id=$1
	want_engine=$(task_field engine)
	# Скрипт зеркала отправляет разработчикам podkop модель роутера, список пакетов и память. Берём его, только если
	# на сайте об этом предупредили (mirror), выбрали podkop-engine или он уже стоит: он есть только на зеркале
	mirror_ok=$(task_field mirror)
	{ [ "$want_engine" = 1 ] || sb_engine; } && mirror_ok=1
	if [ ! -x /etc/init.d/podkop ]; then
		add_result "$id" false "podkop не установлен"
		return
	fi
	if tim_core; then
		add_result "$id" false "на роутере стоит лёгкий движок tim-core, обычный podkop ему не подойдёт: не хватит памяти"
		return
	fi
	old=$(podkop show_version 2>/dev/null | head -n 1)
	old_sb=$(sing-box version 2>/dev/null | head -n 1 | awk '{print $3}')
	case "$old" in
		''|v0.[0-6].*|0.[0-6].*)
			add_result "$id" false "podkop ${old:-неизвестной версии} слишком старый: обновление сбросит его настройки. Обновите вручную по SSH (команда установки с --update-podkop)"
			return
			;;
	esac
	if [ "$want_engine" = 1 ] && sb_engine; then
		want_engine=0
	fi
	f="$RUN_DIR/podkop-install.sh"
	ulog="$RUN_DIR/podkop-update.log"
	mkdir -p "$RUN_DIR"
	via=""
	# Официальный установщик с GitHub; движок podkop-engine и недоступный GitHub — через зеркало разработчиков podkop
	# Где уже стоит podkop-engine, официальный установщик мог бы вернуть обычный sing-box — только зеркало
	if [ "$want_engine" != 1 ] && ! sb_engine && curl -sfL -m 90 -o "$f" "$PODKOP_INSTALLER" && head -n 1 "$f" | grep -q '^#!/bin/sh' && sh -n "$f"; then
		via=github
	elif [ "$mirror_ok" = 1 ] && curl -sfL -m 120 -o "$f" "$PODKOP_MIRROR" && head -n 1 "$f" | grep -q '^#!/bin/sh' && sh -n "$f"; then
		via=mirror
	else
		rm -f "$f"
		add_result "$id" false "не удалось скачать установщик podkop с GitHub$([ "$mirror_ok" = 1 ] && echo ' и с зеркала podkop')"
		return
	fi
	log "обновляю podkop ($old, sing-box $old_sb) через $via$([ "$want_engine" = 1 ] && echo ', переход на podkop-engine')"
	: > "$ulog"
	if [ "$via" = github ]; then
		printf 'n\nn\nn\nn\nn\n' | sh "$f" >> "$ulog" 2>&1
		rc=$?
		# Официальный установщик не справился (часто пакеты с GitHub не скачиваются) — зеркало podkop
		if [ "$rc" != 0 ] && [ "$mirror_ok" = 1 ] && curl -sfL -m 120 -o "$f" "$PODKOP_MIRROR" && head -n 1 "$f" | grep -q '^#!/bin/sh' && sh -n "$f"; then
			log "официальный установщик podkop завершился с ошибкой, пробую зеркало podkop"
			via=mirror
			sh "$f" < /dev/null >> "$ulog" 2>&1
			rc=$?
		fi
	else
		# Без терминала скрипт зеркала на все вопросы отвечает «нет». Для перехода на podkop-engine отвечаем «да»
		# ровно на один вопрос — «заменить sing-box на podkop-engine?»: строку вопроса находим и меняем, только если
		# она в скрипте есть и одна. Саму замену скрипт делает своими средствами — одинаково для opkg и apk (OpenWrt 25+).
		if [ "$want_engine" = 1 ]; then
			if [ "$(grep -c 'if ask "$_pq" pdk_replace; then' "$f")" = 1 ]; then
				sed -i 's/if ask "$_pq" pdk_replace; then/if true; then/' "$f"
				if ! sh -n "$f"; then
					rm -f "$f"
					add_result "$id" false "скрипт зеркала podkop изменился, перейти на podkop-engine автоматически не получилось; на роутере по SSH: wget -O - $PODKOP_MIRROR | sh"
					return
				fi
			elif command -v opkg >/dev/null 2>&1; then
				# Скрипт зеркала изменился: старый способ — убрать обычный sing-box заранее, тогда скрипт ставит движок сам
				/etc/init.d/podkop stop >/dev/null 2>&1
				opkg remove sing-box --force-depends >> "$ulog" 2>&1
			else
				rm -f "$f"
				add_result "$id" false "скрипт зеркала podkop изменился, перейти на podkop-engine автоматически не получилось; на роутере по SSH: wget -O - $PODKOP_MIRROR | sh"
				return
			fi
		fi
		sh "$f" < /dev/null >> "$ulog" 2>&1
		rc=$?
		# Движок не встал — вернуть обычный sing-box, чтобы podkop не остался без него
		if ! command -v sing-box >/dev/null 2>&1; then
			log "sing-box после установки не найден, возвращаю пакет sing-box"
			if command -v apk >/dev/null 2>&1; then
				apk update >/dev/null 2>&1
				apk add sing-box >> "$ulog" 2>&1
			else
				opkg update >/dev/null 2>&1
				opkg install sing-box >> "$ulog" 2>&1
			fi
			rc=1
		fi
		if [ "$want_engine" = 1 ] && ! sb_engine; then
			rc=1
			echo "podkop-engine не установился" >> "$ulog"
		fi
	fi
	rm -f "$f"
	# Совет разработчика podkop: после обновления очистить кэш LuCI
	rm -rf /tmp/luci-*
	new=$(podkop show_version 2>/dev/null | head -n 1)
	new_sb=$(sing-box version 2>/dev/null | head -n 1 | awk '{print $3}')
	/etc/init.d/podkop restart >/dev/null 2>&1
	PODKOP_CHANGED=1
	eng_note=""
	sb_engine && eng_note=" (движок podkop-engine)"
	if [ "$rc" != 0 ] && [ "$new" = "$old" ] && [ "$new_sb" = "$old_sb" ]; then
		add_result "$id" false "установщик podkop ($via) остановился: $(grep -v '^[[:space:]]*$' "$ulog" | tail -n 2 | sed 's/\x1b\[[0-9;]*m//g' | tr '\n' ' ' | cut -c1-300)"
		return
	fi
	if [ "$new" = "$old" ] && [ "$new_sb" = "$old_sb" ]; then
		add_result "$id" true "podkop уже последней версии ($new), sing-box $new_sb$eng_note; кэш LuCI очищен"
	else
		add_result "$id" true "podkop $old → $new, sing-box $old_sb → $new_sb$eng_note (через $([ "$via" = github ] && echo GitHub || echo зеркало podkop)); кэш LuCI очищен"
	fi
}

# Перезагрузка по кнопке на сайте: сначала отправляем ответ, потом перезагружаемся (в run).
# Если ответ не дошёл и сервер прислал задачу снова — второй раз не перезагружаемся.
t_reboot() {
	id=$1
	if [ "$(cat "$CONF_DIR/reboot_id" 2>/dev/null)" = "$id" ]; then
		add_result "$id" true "роутер перезагружен"
		return
	fi
	echo "$id" > "$CONF_DIR/reboot_id"
	add_result "$id" true "перезагружаюсь, роутер вернётся на связь через 1-3 минуты"
	REBOOT_NOW=1
}

# Часовой пояс с сайта: имя зоны (Asia/Krasnoyarsk) и строка TZ (<+07>-7). Время в журналах роутера,
# сторожа и агента — по этому поясу.
t_set_timezone() {
	id=$1
	tz_zone=$(task_field zone)
	tz_str=$(task_field tz)
	case "$tz_zone" in ''|*[!A-Za-z0-9/_+-]*) add_result "$id" false "недопустимый пояс: $tz_zone"; return ;; esac
	case "$tz_str" in ''|*[!A-Za-z0-9\<\>+,.:/-]*) add_result "$id" false "недопустимая строка TZ: $tz_str"; return ;; esac
	tz_old="$(uci -q get system.@system[0].zonename) ($(date +%z))"
	uci -q set system.@system[0].zonename="$tz_zone"
	uci -q set system.@system[0].timezone="$tz_str"
	uci -q commit system
	/etc/init.d/system reload >/dev/null 2>&1
	echo "$tz_str" > /tmp/TZ 2>/dev/null
	export TZ="$tz_str"
	add_result "$id" true "часовой пояс: $tz_old → $tz_zone ($(date +%z)), время на роутере $(date '+%d.%m %H:%M')"
}

# Ключи по запросу владельца: ссылка подписки, все ключи из неё, одиночные ключи и настройки outbound.
# Уходят только в ответ на эту задачу и только с разрешением keys, которое включается на роутере. Сайт шифрует их
# для браузера, из которого пришёл запрос, и через 10 минут удаляет.
add_result_secret() { # id ok сообщение json
	(umask 077; printf '{"id":%s,"ok":%s,"msg":%s,"secret":%s}\n' "$(json_num "$1")" "$2" "$(json_str "$3")" "$4" >> "$SECRET_RESULTS")
	log "задача #$1: $2 · $3"
	TASKS_DONE=1
}

keys_links_json() { # файл со ссылками → [{"name":…,"link":…}]
	kl_out=""
	while IFS= read -r kl_l; do
		case "$kl_l" in
			[a-z0-9]*://*) ;;
			*) continue ;;
		esac
		kl_n=""
		case "$kl_l" in *\#*) kl_n=$(urldecode "${kl_l#*#}") ;; esac
		kl_why=$(link_unsupported "$kl_l")
		kl_out="$kl_out${kl_out:+,}$(printf '{"name":%s,"link":%s,"why":%s}' "$(json_str "$kl_n")" "$(json_str "$kl_l")" "$(json_str "$kl_why")")"
	done < "$1"
	printf '[%s]' "$kl_out"
}

t_show_keys() {
	id=$1
	sk_only=$(task_field section)
	sb_engine && SB_XHTTP=1 || SB_XHTTP=0
	sk_out=""
	sk_n=0
	for sk_s in $(podkop_sections); do
		[ -n "$sk_only" ] && [ "$sk_s" != "$sk_only" ] && continue
		[ "$(opt "$sk_s" connection_type)" = proxy ] || continue
		sk_pc=$(opt "$sk_s" proxy_config_type)
		sk_key=""
		sk_ob=""
		sk_url=""
		sk_src=""
		: > "$RUN_DIR/keys.list"
		case "$sk_pc" in
			url) sk_key=$(opt "$sk_s" proxy_string) ;;
			outbound) sk_ob=$(opt "$sk_s" outbound_json) ;;
		esac
		if [ -s "$SUB_DIR/$sk_s.url" ]; then
			sk_url=$(cat "$SUB_DIR/$sk_s.url")
			# Все ключи подписки, как их видит приложение; не скачалась — те, что сейчас в работе
			if sub_fetch "$sk_url" "$RUN_DIR/keys.all" "$sk_s"; then
				grep -E '^[a-z0-9]+://' "$RUN_DIR/keys.all" > "$RUN_DIR/keys.list"
				sk_src=fresh
			else
				cp "$SUB_DIR/$sk_s.links" "$RUN_DIR/keys.list" 2>/dev/null
				sk_src=saved
			fi
			rm -f "$RUN_DIR/keys.all"
		elif [ "$sk_pc" = urltest ] || [ "$sk_pc" = selector ]; then
			uci -q get "podkop.$sk_s.${sk_pc}_proxy_links" | tr ' ' '\n' > "$RUN_DIR/keys.list"
		fi
		sk_out="$sk_out${sk_out:+,}$(printf '{"name":%s,"key":%s,"outbound":%s,"sub_url":%s,"src":%s,"links":%s}' \
			"$(json_str "$sk_s")" "$(json_str "$sk_key")" "$(json_str "$sk_ob")" "$(json_str "$sk_url")" "$(json_str "$sk_src")" \
			"$(keys_links_json "$RUN_DIR/keys.list")")"
		sk_n=$((sk_n + 1))
	done
	rm -f "$RUN_DIR/keys.list"
	if [ "$sk_n" = 0 ]; then
		add_result "$id" false "${sk_only:+в секции $sk_only }нет ключей прокси"
		return
	fi
	add_result_secret "$id" true "ключи переданы на сайт (секций: $sk_n)" "{\"sections\":[$sk_out]}"
}

# ---------- Тариф ----------
# Если роутер не входит в тариф, сайт им не управляет и подписки сами не обновляются.
# Сторож и podkop работают всегда, есть ли связь с сайтом и тариф или нет.

SVC_OFF="$CONF_DIR/svc_off"
WD_SVC_OFF="/etc/inet-watchdog/svc_off"

svc_set() { # on|off [причина]
	if [ "$1" = "on" ]; then
		[ -f "$SVC_OFF" ] || return 0
		rm -f "$SVC_OFF"
		log "управление с сайта снова включено"
		return 0
	fi
	[ "$(cat "$SVC_OFF" 2>/dev/null)" = "$2" ] && return 0
	mkdir -p "$CONF_DIR"
	printf '%s' "$2" > "$SVC_OFF"
	log "управление с сайта выключено: $2. Сторож и podkop работают"
}

# До 2.28 агент останавливал сторожа без тарифа и без связи с сайтом. Возвращаем его в работу
svc_migrate() {
	rm -f "$CONF_DIR/last_ok"
	case "$(cat "$SVC_OFF" 2>/dev/null)" in "нет связи с сервисом"*) rm -f "$SVC_OFF" ;; esac
	[ -f "$WD_SVC_OFF" ] || return 0
	rm -f "$WD_SVC_OFF"
	[ -x /etc/init.d/inet-watchdog ] || return 0
	log "снова включаю сторожа интернета"
	/etc/init.d/inet-watchdog enable
	/etc/init.d/inet-watchdog restart >/dev/null 2>&1
}

# После удачного выхода на связь
svc_seen() {
	SVC_UNINSTALL=0
	[ "$(jsonfilter -s "$1" -e '@.uninstall' 2>/dev/null)" = "true" ] && SVC_UNINSTALL=1
	case "$(jsonfilter -s "$1" -e '@.svc' 2>/dev/null)" in
		on) svc_set on ;;
		off) svc_set off "$(jsonfilter -s "$1" -e '@.svc_reason' 2>/dev/null | head -c 200)" ;;
	esac
}

# Кабинет удалён или роутер удалён из системы: убираем сторожа и агента (podkop и его настройки остаются)
self_uninstall() {
	log "роутер удалён из сервиса, удаляю сторожа и агента (podkop остаётся)"
	[ -x /usr/bin/inet-watchdog ] && /usr/bin/inet-watchdog uninstall >/dev/null 2>&1
	rm -rf /etc/inet-watchdog
	( trap '' HUP TERM; sleep 2; do_uninstall ) </dev/null >/dev/null 2>&1 &
}

# ---------- Страница LuCI: «Только чтение» ----------
# Пока галочка стоит, агент по-прежнему сообщает состояние роутера, но задачи с сайта не выполняет.
# Снять её можно только на самом роутере.

readonly_on() {
	[ -f "$RO_FILE" ]
}

readonly_set() { # on|off
	case "$1" in
		on) mkdir -p "$CONF_DIR" && : > "$RO_FILE" || return 1; log "только чтение: включено" ;;
		off) rm -f "$RO_FILE" || return 1; log "только чтение: выключено" ;;
		*) echo "Использование: $NAME readonly on|off"; return 1 ;;
	esac
}

luci_state() {
	load_conf
	printf '{"version":%s,"readonly":%s,"perms":%s,"server":%s,"linked":%s,"last_sync":%s,"sent":{"sync":%s,"event":%s,"register":%s,"report":%s,"log":%s}}\n' \
		"$(json_str "$VERSION")" "$(readonly_on && echo true || echo false)" "$(perms_json)" \
		"$(json_str "$SERVER")" "$([ -n "$TOKEN" ] && echo true || echo false)" "$(json_str "$(cat "$RUN_DIR/last_sync" 2>/dev/null)")" \
		"$(json_str "$(sent_time sync)")" "$(json_str "$(sent_time event)")" "$(json_str "$(sent_time register)")" "$(json_str "$(sent_time report)")" \
		"$(json_str "$(tail -n 20 "$SENT_LOG" 2>/dev/null | tr '\n' '|')")"
}

write_luci() {
	[ -d /www/luci-static/resources ] && [ -d /usr/share/rpcd/acl.d ] || return 0
	mkdir -p /www/luci-static/resources/view /usr/share/luci/menu.d
	cat > "$LUCI_MENU" <<EOF
{
	"admin/services/$NAME": {
		"title": "Тим-роутеры",
		"order": 91,
		"action": { "type": "view", "path": "$NAME" },
		"depends": { "acl": [ "luci-app-$NAME" ] }
	}
}
EOF
	cat > "$LUCI_ACL" <<EOF
{
	"luci-app-$NAME": {
		"description": "Тим-роутеры: доступ с сайта",
		"read": {
			"file": { "$BIN luci": [ "exec" ], "$BIN sent sync": [ "exec" ], "$BIN sent event": [ "exec" ],
				"$BIN sent register": [ "exec" ], "$BIN sent report": [ "exec" ] },
			"ubus": { "file": [ "exec" ] }
		},
		"write": {
			"file": { "$BIN readonly on": [ "exec" ], "$BIN readonly off": [ "exec" ],
$(for wl in $PERMS; do printf '\t\t\t\t"%s allow %s": [ "exec" ], "%s deny %s": [ "exec" ],\n' "$BIN" "$wl" "$BIN" "$wl"; done | sed '$s/,$//') },
			"ubus": { "file": [ "exec" ] }
		}
	}
}
EOF
	cat > "$LUCI_VIEW" <<'LUCI_JS_EOF'
'use strict';
'require view';
'require fs';
'require ui';

var BIN = '/usr/bin/tim-agent';
var PERMS = [
	[ 'wifi', 'Wi-Fi', 'Имя сети, канал, защита. Новый пароль с сайта задать можно, посмотреть нынешний нельзя.' ],
	[ 'net', 'LAN и WAN', 'Адрес роутера, раздача адресов, тип подключения к провайдеру. Если после изменения связь пропала, роутер возвращает прежние настройки.' ],
	[ 'devices', 'Устройства в сети', 'Имена, IP- и MAC-адреса подключённых устройств, закрепление адреса за устройством.' ],
	[ 'keys', 'Ключи и ссылки подписок', 'Роутер отдаёт их, только когда в кабинете нажали «Показать ключи» и ввели пароль. Сайт удаляет их через 10 минут.' ]
];

function run(args) {
	return fs.exec(BIN, args).then(function(res) {
		if (res.code !== 0)
			throw new Error(res.stderr || res.stdout || 'код ' + res.code);
		return res.stdout;
	});
}

return view.extend({
	load: function() {
		return run([ 'luci' ]).then(JSON.parse);
	},

	// Галочка, которая сразу сохраняется: args(on) → аргументы tim-agent
	flag: function(id, checked, title, args, yes, no) {
		var box = E('input', { type: 'checkbox', id: id, disabled: L.hasViewPermission() ? null : '' });
		box.checked = checked;
		box.addEventListener('change', function() {
			var on = box.checked;
			box.disabled = true;
			run(args(on)).then(function() {
				ui.addNotification(null, E('p', {}, [ on ? yes : no ]), 'info');
			}).catch(function(e) {
				box.checked = !on;
				ui.addNotification(null, E('p', {}, [ 'Не сохранилось: ' + e.message ]), 'danger');
			}).then(function() { box.disabled = false; });
		});
		return E('p', {}, [ E('label', { 'for': id }, [ box, ' ', E('strong', {}, [ title ]) ]) ]);
	},

	// «Что ушло на сайт»: копии последних отправок, открываются целиком
	sent: function(st) {
		var out = E('pre', { id: 'tim-sent', style: 'display:none;max-height:32em;overflow:auto;white-space:pre-wrap;word-break:break-word' });
		var rows = [
			[ 'sync', 'Состояние роутера', 'Уходит при каждом выходе на связь, обычно раз в 2 минуты.' ],
			[ 'event', 'Последняя отправка с событиями или ответом на задачу', 'Входы на роутер, изменения настроек, результат команды с сайта.' ],
			[ 'register', 'Привязка к кабинету', 'Уходит один раз.' ],
			[ 'report', 'Отчёт для поддержки', 'Только по запросу с сайта.' ]
		].map(function(r) {
			var at = st.sent[r[0]];
			return E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td' }, [ E('strong', {}, [ r[1] ]), E('br'), r[2] ]),
				E('td', { 'class': 'td' }, [ at || 'с перезагрузки не было' ]),
				E('td', { 'class': 'td' }, at ? [ E('button', { 'class': 'btn cbi-button', id: 'tim-sent-' + r[0], click: function() {
					return run([ 'sent', r[0] ]).then(function(text) {
						if (r[0] !== 'report') {
							try { text = JSON.stringify(JSON.parse(text), null, 2); } catch (e) {}
						}
						out.textContent = text;
						out.style.display = '';
						out.scrollIntoView({ block: 'nearest' });
					}).catch(function(e) {
						ui.addNotification(null, E('p', {}, [ 'Не открылось: ' + e.message ]), 'danger');
					});
				} }, [ 'Показать' ]) ] : [])
			]);
		});
		var log = (st.sent.log || '').split('|').filter(function(l) { return l; }).reverse();
		return E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ 'Что ушло на сайт' ]),
			E('p', {}, [ 'Роутер сохраняет копию того, что отправил, и показывает её целиком. Копии лежат в памяти роутера до перезагрузки. Код привязки и ключи в них скрыты.' ]),
			E('table', { 'class': 'table' }, rows),
			out,
			log.length ? E('div', {}, [ E('p', {}, [ 'Привязка, отчёты и выгрузка ключей:' ]), E('ul', {}, log.map(function(l) { return E('li', {}, [ l ]); })) ]) : '',
			E('p', {}, [ 'Вместе с каждой отправкой уходит токен, по которому сайт узнаёт роутер. Сайт видит и внешний IP-адрес, с которого пришёл запрос. Кроме сайта агент обращается к провайдеру вашей подписки за списком серверов, к ipwho.is за страной выхода, к gstatic.com для проверки секций и к GitHub за обновлениями. Если DNS роутера не работает, адрес сайта он спрашивает у публичных DNS.' ])
		]);
	},

	render: function(st) {
		return E('div', {}, [
			E('h2', {}, [ 'Тим-роутеры' ]),
			E('div', { 'class': 'cbi-section' }, [
				this.flag('tim-ro', st.readonly, 'Только чтение: не принимать изменения с сайта',
					function(on) { return [ 'readonly', on ? 'on' : 'off' ]; },
					'Роутер больше не принимает изменения с сайта.', 'Изменения с сайта снова разрешены.'),
				E('p', {}, [ 'Пока галочка стоит, сайт видит состояние роутера и может запросить отчёт, но не может менять настройки, обновлять скрипты и перезагружать роутер. Снять её можно только здесь.' ]),
				E('p', {}, [ 'Сторож интернета, подписки и настройки, сделанные в LuCI, работают как обычно.' ])
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [ 'Что ещё разрешено сайту' ]),
				E('p', {}, [ 'Включить эти разрешения можно только здесь или командой tim-agent setup. Выключить можно и с сайта. Пароли Wi-Fi и PPPoE роутер на сайт не отправляет никогда.' ])
			].concat(PERMS.map(function(p) {
				return E('div', {}, [ this.flag('tim-' + p[0], st.perms[p[0]], p[1],
					function(on) { return [ on ? 'allow' : 'deny', p[0] ]; },
					'Разрешено: ' + p[1] + '.', 'Запрещено: ' + p[1] + '.'), E('p', {}, [ p[2] ]) ]);
			}, this))),
			this.sent(st),
			E('div', { 'class': 'cbi-section' }, [
				E('p', {}, [ 'Агент ' + st.version + '. ' + (st.linked ? 'Привязан к кабинету ' + st.server + '.' : 'К кабинету не привязан.') ]),
				E('p', {}, [ 'Последняя связь с сайтом: ' + (st.last_sync || 'ещё не было') ])
			])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
LUCI_JS_EOF
	rm -f /tmp/luci-indexcache* 2>/dev/null
	rm -rf /tmp/luci-modulecache 2>/dev/null
	/etc/init.d/rpcd reload >/dev/null 2>&1
	return 0
}

# ---------- Режимы ----------

# После обновления прошивки с сохранением настроек podkop пропадает, а DNS роутера остаётся направлен в него,
# и сайты не открываются. Возвращаем DNS, как это сделал бы сам podkop при остановке
dns_orphan_fix() {
	[ -x /etc/init.d/podkop ] && return 0
	do_d='dhcp.@dnsmasq[0]'
	case " $(uci -q get "$do_d.server") " in *" 127.0.0.42 "*) ;; *) return 0 ;; esac
	uci -q delete "$do_d.server"
	for do_s in $(uci -q get "$do_d.podkop_server"); do uci add_list "$do_d.server=$do_s"; done
	do_v=$(uci -q get "$do_d.podkop_noresolv")
	if [ -n "$do_v" ]; then uci set "$do_d.noresolv=$do_v"; else uci -q delete "$do_d.noresolv"; fi
	do_v=$(uci -q get "$do_d.podkop_cachesize")
	[ -n "$do_v" ] && uci set "$do_d.cachesize=$do_v"
	for do_o in podkop_server podkop_noresolv podkop_cachesize; do uci -q delete "$do_d.$do_o"; done
	uci commit dhcp
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
	podkop_note_event "podkop на роутере нет, а DNS был направлен в него (так бывает после обновления прошивки). Вернул обычный DNS. Установите podkop заново"
}

run() {
	load_conf
	if [ -z "$SERVER" ]; then
		log "не задан адрес сервера, переустановите агент"
		sleep 3600
		exit 1
	fi
	log "запущен v$VERSION, сервер $SERVER"
	guard_boot
	dns_orphan_fix
	sub_names_fix
	svc_migrate
	rm -f "$IP_DIR/wan.json" # агенты 2.26-2.28 могли принять за провайдера сервер прокси
	# После загрузки роутера даём подняться сети и podkop
	up=$(cut -d. -f1 /proc/uptime)
	[ "$up" -lt 180 ] && sleep $((180 - up))

	# С 2.11 допуск «держаться за текущий сервер» — 1000 (LuCI не принимает больше): правим старые 30000 сразу
	mig=""
	for f in "$SUB_DIR"/*.sticky; do
		[ -e "$f" ] || continue
		s=${f##*/}
		s=${s%.sticky}
		if [ "$(uci -q get "podkop.$s.urltest_tolerance")" = 30000 ]; then
			uci set "podkop.$s.urltest_tolerance=1000"
			mig=1
		fi
	done
	# С 2.20 — «Когда менять сервер» (по умолчанию: только если другой быстрее на 200 мс): применяем сразу
	for f in "$SUB_DIR"/*.url; do
		[ -e "$f" ] || continue
		s=${f##*/}
		s=${s%.url}
		uci -q get "podkop.$s" >/dev/null && sub_tolerance "$s" && mig=1
	done
	if [ -n "$mig" ]; then
		uci commit podkop
		/etc/init.d/podkop reload >/dev/null 2>&1
		watch_check silent # своё изменение — не сообщать как «изменено не через панель»
		log "допуск автовыбора для «держаться за сервер»: 30000 → 1000 мс"
	fi

	[ -z "$TOKEN" ] && [ -n "$LINK" ] && log "роутер ещё не привязан к кабинету. Откройте $(link_url)"
	link_since=$(date +%s)
	while true; do
		TASKS_DONE=0
		if [ -z "$TOKEN" ] && [ -n "$LINK" ]; then
			STATUS=""
			if ! sync_once; then
				# Первый час спрашиваем часто, чтобы роутер появился в кабинете сразу, потом раз в 5 минут
				if [ $(($(date +%s) - link_since)) -lt 3600 ]; then sleep 15; else sleep 300; fi
				continue
			fi
		else
			# Сайт недоступен: сторож, podkop и подписки работают дальше по настройкам, которые уже есть на роутере
			sync_once || STATUS=${STATUS:-active}
		fi
		# Результаты задач отправляем сразу, не дожидаясь следующего цикла
		[ "$TASKS_DONE" = 1 ] && sync_once
		if [ "$REBOOT_NOW" = 1 ]; then
			log "перезагрузка по команде из панели"
			[ -d /etc/inet-watchdog ] && echo "$(date '+%Y-%m-%d %H:%M:%S') [uptime $(cut -d. -f1 /proc/uptime)s] ПЕРЕЗАГРУЗКА: по команде из панели" >> /etc/inet-watchdog/history.log
			sync
			reboot
			sleep 120
		fi
		[ "$RESTART_FOR_UPDATE" = 1 ] && exit 0
		if [ "$STATUS" = "active" ] && sync_lock; then
			# Секцию для скачивания списков могли удалить в LuCI
			dl_proxy_guard && podkop_apply
			subs_tick
			strict_sync
			ip_tick
			sync_unlock
		fi
		if [ "$STATUS" = "removed" ] && [ "$SVC_UNINSTALL" = 1 ] && ! readonly_on; then
			self_uninstall
			exit 0
		fi
		case "$STATUS" in
			rejected|removed) sleep 3600 ;;
			pending) sleep 60 ;;
			*) agent_wait "$INTERVAL" ;;
		esac
	done
}

write_init() {
	cat > "$INIT" <<EOF
#!/bin/sh /etc/rc.common
# $NAME — агент удалённого управления podkop

START=99
USE_PROCD=1

start_service() {
	procd_open_instance
	procd_set_param command $BIN run
	procd_set_param respawn 3600 10 0
	procd_close_instance
}
EOF
	chmod 755 "$INIT"
}

install_files() {
	tr -d '\r' < "$0" > "$BIN.new" || return 1
	chmod 755 "$BIN.new"
	mv "$BIN.new" "$BIN"
	write_init
	write_luci
	# Ссылки из rc.d тоже: без них после обновления прошивки служба не запустится
	for f in "$BIN" "$INIT" "/etc/rc.d/S99$NAME" "$CONF_DIR/" "$LUCI_VIEW" "$LUCI_MENU" "$LUCI_ACL"; do
		grep -qxF "$f" /etc/sysupgrade.conf 2>/dev/null || echo "$f" >> /etc/sysupgrade.conf
	done
}

do_install() {
	[ "$(id -u)" = "0" ] || { echo "Нужно запускать от root"; exit 1; }
	for t in curl jsonfilter uci; do
		command -v "$t" >/dev/null || { echo "Не найден $t. Установите: opkg install $t (или apk add $t)"; exit 1; }
	done
	[ -x /etc/init.d/podkop ] || echo "Внимание: podkop не найден. Агент будет работать, но управлять ему будет нечем."

	load_conf
	[ -n "$1" ] && SERVER=${1%/}
	if [ -n "$2" ]; then
		INVITE=$2
		LINK=""
		[ "$3" = "link" ] && LINK=1
	fi
	case "$INVITE" in *[!a-f0-9]*) echo "Недопустимый код приглашения"; exit 1 ;; esac
	if [ -z "$SERVER" ]; then
		echo "Укажите адрес сервера: sh $0 install https://адрес-сервера (готовая команда есть в панели: «Как подключить роутер»)"
		exit 1
	fi
	case "$SERVER" in
		http://*|https://*) ;;
		*) echo "Адрес сервера должен начинаться с http:// или https://"; exit 1 ;;
	esac
	case "$SERVER" in
		*[\"\'\ \\]*) echo "Недопустимый адрес сервера"; exit 1 ;;
	esac

	install_files || { echo "Не удалось скопировать агент"; exit 1; }
	save_conf
	PERMS_FRESH=0
	[ -z "$TOKEN" ] && [ ! -f "$PERMS_FILE" ] && [ ! -f "$RO_FILE" ] && PERMS_FRESH=1
	if [ -n "$ALLOW" ]; then
		# Разрешения перечислены в команде установки
		for f in $PERMS; do case ",$ALLOW," in *",$f,"*|*,all,*) perm_set "$f" 1 ;; *) perm_set "$f" 0 ;; esac; done
		perms_show
	else
		perms_ask new
	fi
	"$INIT" enable
	"$INIT" restart
	echo "$NAME v$VERSION установлен, сервер: $SERVER"
	if [ -z "$TOKEN" ] && [ -n "$LINK" ]; then
		echo "Осталось привязать роутер к кабинету: $(link_url)"
	elif [ -z "$TOKEN" ]; then
		echo "Роутер зарегистрируется в течение 3 минут после загрузки (или сразу, если он уже работает)."
		echo "Подтвердите его в панели: он появится в «Ждут подтверждения»."
	fi
}

do_uninstall() {
	[ -f "$INIT" ] && { "$INIT" stop; "$INIT" disable; }
	strict_off
	rm -f "$INIT" "$BIN" "$BIN.prev" "$LUCI_VIEW" "$LUCI_MENU" "$LUCI_ACL"
	rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache
	/etc/init.d/rpcd reload >/dev/null 2>&1
	rm -rf "$CONF_DIR" "$RUN_DIR"
	sed -i "\#$NAME#d" /etc/sysupgrade.conf 2>/dev/null
	echo "$NAME удалён."
}

do_status() {
	load_conf
	printf 'Агент: v%s\nСервер: %s\nЗарегистрирован: %s\n' "$VERSION" "${SERVER:-не задан}" "$([ -n "$TOKEN" ] && echo да || echo нет)"
	[ -z "$TOKEN" ] && [ -n "$LINK" ] && printf 'Привязать к кабинету: %s\n' "$(link_url)"
	printf 'Статус на сервере: %s\n' "$(cat "$RUN_DIR/status" 2>/dev/null || echo неизвестно)"
	printf 'Последний выход на связь: %s\n' "$(cat "$RUN_DIR/last_sync" 2>/dev/null || echo не было)"
	readonly_on && echo "Только чтение: включено, изменения с сайта не принимаются"
	for s in $PERMS; do perm_on "$s" && echo "Сайту разрешено: $(perm_title "$s")"; done
	printf 'Служба: '
	"$INIT" status 2>/dev/null || echo "не установлена"
	echo "--- Секции podkop"
	clash_api_addr
	echo "clash API: ${CLASH_ADDR:-не найден}"
	for s in $(podkop_sections); do
		ct=$(opt "$s" connection_type)
		if [ "$ct" = "proxy" ] || [ "$ct" = "vpn" ]; then
			section_delay "$s"
			if [ -n "$DELAY" ]; then echo "OK    $s: $DELAY мс"; else echo "FAIL  $s: $DELAY_ERR"; fi
		else
			echo "      $s: $ct"
		fi
	done
}

case "$1" in
	install)       do_install "$2" "$3" "$4" ;;
	install-files) install_files ;;
	uninstall)     do_uninstall ;;
	run)           private_dirs; run ;;
	report)        private_dirs; load_conf; report_text ;;
	sync)
		private_dirs
		load_conf
		sync_once && echo "OK: статус на сервере: $STATUS"
		[ "$TASKS_DONE" = 1 ] && sync_once
		[ "$REBOOT_NOW" = 1 ] && { echo "перезагрузка по команде из панели"; sync; reboot; }
		true
		;;
	status)        do_status ;;
	readonly)      readonly_set "$2" ;;
	setup)         private_dirs; perms_ask ;;
	allow)         shift; perm_cmd 1 "$@" ;;
	deny)          shift; perm_cmd 0 "$@" ;;
	perms)         perms_show ;;
	keys)          case "$2" in on) perm_cmd 1 keys ;; off) perm_cmd 0 keys ;; *) echo "Использование: $NAME keys on|off"; exit 1 ;; esac ;;
	luci)          luci_state ;;
	sent)          load_conf; sent_show "$2" ;;
	*)
		echo "$NAME v$VERSION"
		echo "Использование: $0 {install [адрес-сервера]|uninstall|status|sync|report|sent|setup|perms|allow|deny ЧТО|readonly on|off}"
		exit 1
		;;
esac
