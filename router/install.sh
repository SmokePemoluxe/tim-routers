#!/bin/sh
# Установка одной командой: движок (если его нет) + сторож интернета + агент управления.
# Движок выбирается по роутеру: на обычный ставится podkop с sing-box, на слабый лёгкий tim-core.
#
# Часть сервиса https://tim-services.ru/router/ · исходный код: https://github.com/SmokePemoluxe/tim-routers
# Лицензия: GPL-3.0-or-later (файл LICENSE в репозитории).
#
#   sh <(wget -O - https://raw.githubusercontent.com/SmokePemoluxe/tim-routers/main/router/install.sh) https://tim-services.ru/router
#
# В конце установщик покажет ссылку: откройте её и привяжите роутер к своему кабинету. До этого данные о роутере
# никуда не отправляются. Адрес после команды можно не писать, он такой по умолчанию.
# Флаги:
#   --no-podkop      не ставить podkop, даже если его нет
#   --update-podkop  обновить уже установленный podkop официальным установщиком
#   --podkop-mirror  ставить/обновлять podkop скриптом с зеркала podkop (с движком podkop-engine). Этот скрипт отправляет
#                    разработчикам podkop модель роутера, список пакетов и память. Без флага установщик сначала спросит
#   --tim-core       поставить лёгкий движок tim-core вместо podkop и sing-box (на слабых роутерах ставится сам)
#   --ref ВЕРСИЯ     ветка или тег на GitHub (по умолчанию main). Подпись есть у выпусков начиная с 2.26
#   --allow СПИСОК   что разрешить сайту, без вопросов: wifi,net,devices,keys через запятую, all или none. Без флага
#                    установщик спросит в консоли. Включить потом можно только на роутере: tim-agent setup или LuCI
#   --code КОД       одноразовый код из кабинета: роутер сразу попадёт в него, без ссылки

REPO="SmokePemoluxe/tim-routers"
REF="main"
# Открытый ключ выпусков. Закрытый не хранится ни на сайте, ни на GitHub: без него подменить скрипты нельзя
RELEASE_KEY="RWRo7hPX8ouqnYzvta7l6A8oEe3a9iNNavutgZOc2wWe40JUzNLYuiAr"
SUMS=/tmp/tr-sums
SERVER="https://tim-services.ru/router"
WITH_PODKOP=1
UPDATE_PODKOP=0
CODE=""
ALLOW=""
PODKOP_INSTALLER="https://raw.githubusercontent.com/itdoginfo/podkop/refs/heads/main/install.sh"
PODKOP_MIRROR="https://mirror.podkop.net/urjw/scripts/bootstrap.sh"
PODKOP_VIA_MIRROR=0
TINY=0

say() { printf '\n\033[1m%s\033[0m\n' "$*"; }

# Скачать: сначала по IPv4 (частая причина «Operation not permitted» — IPv6 без маршрута), потом как есть, потом curl
fetch_url() { # адрес файл
	wget -4 -q -O "$2" "$1" 2>/dev/null && [ -s "$2" ] && return 0
	wget -q -O "$2" "$1" 2>/dev/null && [ -s "$2" ] && return 0
	command -v curl >/dev/null 2>&1 && curl -4 -sfL -m 60 -o "$2" "$1" && [ -s "$2" ] && return 0
	rm -f "$2"
	return 1
}

# Список контрольных сумм выпуска и подпись к нему: с GitHub, а если не вышло — через сервер
get_sums() {
	command -v usign >/dev/null 2>&1 || pkg_install usign >/dev/null 2>&1
	command -v usign >/dev/null 2>&1 || die "нет программы usign, проверить подпись скриптов нечем. Установите пакет usign и запустите ещё раз"
	rm -rf "$SUMS"
	mkdir -p "$SUMS"
	printf 'untrusted comment: tim-routers\n%s\n' "$RELEASE_KEY" > "$SUMS/key"
	for gs_from in "$RAW/" "$SERVER/dl.php?f="; do
		[ "$gs_from" != "$RAW/" ] && [ "$REF" != main ] && continue
		fetch_url "${gs_from}SHA256SUMS" "$SUMS/SHA256SUMS" && fetch_url "${gs_from}SHA256SUMS.sig" "$SUMS/SHA256SUMS.sig" || continue
		usign -V -q -m "$SUMS/SHA256SUMS" -x "$SUMS/SHA256SUMS.sig" -p "$SUMS/key" 2>/dev/null || continue
		RELEASE=$(sed -n '1s/^# release \([0-9]\{14\}\)$/\1/p' "$SUMS/SHA256SUMS")
		[ -n "$RELEASE" ] || continue
		awk -v n="$RELEASE" -v o="$(cat /etc/tim-agent/release 2>/dev/null || echo 0)" 'BEGIN { exit n + 0 < o + 0 }' ||
			die "этот выпуск старее установленного на роутере"
		return 0
	done
	net_diag
	die "не удалось получить подписанный список файлов: нет доступа к GitHub и серверу или подпись не подходит. Если выпуск вышел только что, повторите через 10 минут"
}

sum_ok() { # имя файл
	so_want=$(awk -v f="$1" '$2 == f { print $1 }' "$SUMS/SHA256SUMS")
	[ -n "$so_want" ] && [ "$so_want" = "$(sha256sum < "$2" | cut -d' ' -f1)" ]
}

# Наш файл: с GitHub, а если не вышло — через сервер. Берём, только если сумма совпала с подписанной
fetch_script() { # имя файл
	fetch_url "$RAW/$1" "$2" && sum_ok "$1" "$2" && return 0
	if [ "$REF" = main ] && fetch_url "$SERVER/dl.php?f=$1" "$2" && sum_ok "$1" "$2"; then
		echo "($1 через сервер: с GitHub скачать не получилось)"
		return 0
	fi
	rm -f "$2"
	return 1
}

# Что мешает скачивать — чтобы было что прислать в поддержку
net_diag() {
	echo "--- Диагностика сети"
	echo "время роутера: $(date)"
	echo "маршрут по умолчанию: $(ip route show default 2>/dev/null | head -n 1)"
	echo "IPv6 по умолчанию: $(ip -6 route show default 2>/dev/null | head -n 1)"
	echo "DNS github: $(nslookup raw.githubusercontent.com 2>/dev/null | awk '/^Address/ {print $NF}' | tr '\n' ' ')"
	if ping -c 1 -W 3 8.8.8.8 >/dev/null 2>&1; then echo "пинг 8.8.8.8: есть"; else echo "пинг 8.8.8.8: НЕТ"; fi
	for p in banip adblock adblock-fast https-dns-proxy podkop; do
		[ -x "/etc/init.d/$p" ] && echo "установлен: $p (может ограничивать исходящие соединения)"
	done
	echo "правил drop/reject в исходящем фильтре: $(nft list chain inet fw4 output 2>/dev/null | grep -ciE 'drop|reject')"
}
die() { printf '\n\033[31mОшибка: %s\033[0m\n' "$*"; exit 1; }

while [ $# -gt 0 ]; do
	case "$1" in
		--no-podkop) WITH_PODKOP=0 ;;
		--update-podkop) UPDATE_PODKOP=1 ;;
		--podkop-mirror) PODKOP_VIA_MIRROR=1 ;;
		--tim-core) TINY=1 ;;
		--ref) shift; REF=$1 ;;
		--code) shift; CODE=$1 ;;
		--allow) shift; ALLOW=$1 ;;
		http://*|https://*) SERVER=${1%/} ;;
		*) die "непонятный параметр: $1" ;;
	esac
	shift
done
case "$REF" in
	''|*[!A-Za-z0-9._-]*) die "недопустимая версия: $REF" ;;
esac
case "$CODE" in
	*[!a-f0-9]*) die "недопустимый код приглашения: $CODE" ;;
esac
case "$ALLOW" in
	*[!a-z,]*) die "непонятный список разрешений: $ALLOW" ;;
	''|none|all) ;;
	*) for a in $(echo "$ALLOW" | tr ',' ' '); do case "$a" in wifi|net|devices|keys) ;; *) die "нет такого разрешения: $a. Есть wifi, net, devices, keys" ;; esac; done ;;
esac
RAW="https://raw.githubusercontent.com/$REPO/$REF/router"

[ "$(id -u)" = "0" ] || die "запускайте от root"
[ -f /etc/openwrt_release ] || die "это не OpenWrt"
. /etc/openwrt_release
say "Роутер: $(ubus call system board 2>/dev/null | jsonfilter -e '@.model' 2>/dev/null), OpenWrt $DISTRIB_RELEASE"

# Лёгкий движок: для роутеров, где podkop с sing-box не помещаются. Одна сборка подходит всему семейству процессоров.
is_tiny() { [ -x /usr/bin/tim-core ]; }
case "$DISTRIB_ARCH" in
	mipsel_*) CORE=mipsel_24kc ;; # MediaTek MT7620, MT7621, MT7628
	mips_*) CORE=mips_24kc ;; # Atheros и Qualcomm AR9xxx, QCA9xxx
	arm_cortex-a*) CORE=arm ;; # Qualcomm IPQ40xx, Broadcom
	aarch64_*) CORE=aarch64 ;; # MediaTek Filogic, MT7622, Qualcomm IPQ60xx
	*) CORE="" ;;
esac

# --- Проверка системы: до любых изменений. Не подходит — ничего не ставим. ---
# podkop + sing-box реально занимают около 20 МБ флеша (флеш у роутеров сжимающий; в распакованном виде sing-box — ~40 МБ)
# и требуют памяти: sing-box на роутере с 64 МБ не уживается.
say "Проверяю, подходит ли роутер"
check_fail=""
major=$(echo "$DISTRIB_RELEASE" | cut -d. -f1)
case "$major" in
	''|*[!0-9]*) [ "$DISTRIB_RELEASE" = "SNAPSHOT" ] || check_fail="$check_fail\n  - не удалось определить версию OpenWrt ($DISTRIB_RELEASE)" ;;
	*) [ "$major" -ge 23 ] || check_fail="$check_fail\n  - OpenWrt $DISTRIB_RELEASE слишком старый: нужен 23.05 или новее" ;;
esac
mem_mb=$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)
flash_kb=$(df -k /overlay 2>/dev/null | awk 'NR==2 {print $4}')
[ -n "$flash_kb" ] || flash_kb=$(df -k / | awk 'NR==2 {print $4}')
if is_tiny; then
	TINY=1
elif [ ! -x /etc/init.d/podkop ] && [ "$WITH_PODKOP" = "1" ] && [ -n "$CORE" ]; then
	# Слабый роутер: памяти меньше 128 МБ (ядро показывает чуть меньше) или мало места для sing-box
	{ [ "${mem_mb:-0}" -lt 120 ] || [ "${flash_kb:-0}" -lt 24576 ]; } && TINY=1
elif [ "$TINY" = "1" ] && [ -x /etc/init.d/podkop ]; then
	check_fail="$check_fail\n  - уже установлен podkop. Чтобы поставить tim-core, сначала удалите podkop и sing-box"
fi
[ "$TINY" = "1" ] && [ -z "$CORE" ] && check_fail="$check_fail\n  - движок tim-core для процессора $DISTRIB_ARCH пока не собран"
need_mem=120
mem_text=128
[ "$TINY" = "1" ] && need_mem=50 && mem_text=64
[ "${mem_mb:-0}" -ge "$need_mem" ] || check_fail="$check_fail\n  - мало оперативной памяти: ${mem_mb} МБ, нужно от $mem_text МБ"
if is_tiny; then
	need_kb=1024
elif [ "$TINY" = "1" ]; then
	need_kb=6144
elif [ -x /etc/init.d/podkop ] || [ "$WITH_PODKOP" = "0" ]; then
	need_kb=2048
else
	need_kb=24576
fi
[ "${flash_kb:-0}" -ge "$need_kb" ] || check_fail="$check_fail\n  - мало свободного места во флеш-памяти: $((${flash_kb:-0} / 1024)) МБ, нужно от $((need_kb / 1024)) МБ$([ "$need_kb" = 24576 ] && echo ' (podkop и sing-box занимают около 20 МБ; роутеры с флешем 16 МБ и меньше не подходят)')"
if [ -n "$check_fail" ]; then
	printf '\n\033[31m%s\033[0m' "Роутер не подходит, ничего не установлено:"
	printf "$check_fail\n"
	echo
	echo "Требования: OpenWrt 24.10 или новее (на 23.05 podkop ставится только с зеркала его разработчиков), оперативная память от 128 МБ, свободно во флеше от 24 МБ. Слабому роутеру на MIPS или ARM хватит 64 МБ памяти и 6 МБ во флеше: на него ставится лёгкий движок tim-core."
	exit 1
fi
echo "OK: OpenWrt $DISTRIB_RELEASE, память ${mem_mb} МБ, свободно во флеше $((flash_kb / 1024)) МБ"
if [ "$TINY" = "1" ]; then
	echo "Движок: tim-core, лёгкая замена podkop и sing-box для слабых роутеров"
elif [ "$WITH_PODKOP" = "1" ]; then
	echo "Движок: podkop и sing-box"
fi

case "$SERVER" in
	http://*|https://*) ;;
	*) die "адрес сервера должен начинаться с https://" ;;
esac
case "$SERVER" in
	*[\"\'\ \\]*) die "недопустимый адрес сервера" ;;
esac

# --- 0. Есть ли интернет ---
# Частая ловушка: podkop установлен, но не настроен (нет ключа) — sing-box не запущен,
# а DNS роутера всё равно направлен в него. Тогда пинг по IP проходит, а ни один сайт не открывается.
podkop_stopped=0
say "Проверяю интернет"
if ! ping -c 1 -W 3 8.8.8.8 >/dev/null 2>&1 && ! ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1; then
	die "у роутера нет интернета (не проходит даже пинг до 8.8.8.8), проверьте подключение WAN"
fi
if ! nslookup raw.githubusercontent.com >/dev/null 2>&1; then
	if [ -x /etc/init.d/podkop ] && ! pidof sing-box >/dev/null; then
		echo "podkop установлен, но не работает (скорее всего, в секции нет ключа) и ломает DNS роутера."
		echo "Временно останавливаю podkop. После установки задайте ключ в панели, и он запустится."
		/etc/init.d/podkop stop >/dev/null 2>&1
		podkop_stopped=1
		sleep 3
	fi
	nslookup raw.githubusercontent.com >/dev/null 2>&1 ||
		die "не работает DNS роутера: пинг по IP есть, а адреса сайтов не узнаются. Проверьте DNS в LuCI (Сеть → DHCP и DNS)"
fi
echo "OK"

pkg_install() {
	if command -v apk >/dev/null 2>&1; then
		apk update >/dev/null 2>&1
		apk add "$@"
	else
		opkg update >/dev/null 2>&1
		opkg install "$@"
	fi
}

# --- 1. Пакеты ---
say "1/4 Проверяю нужные пакеты"
for p in curl jsonfilter; do
	if ! command -v "$p" >/dev/null 2>&1; then
		echo "ставлю $p…"
		pkg_install "$p" || die "не удалось установить $p: нет интернета или места?"
	fi
done
# Ключи подписок приходят в base64, а в маленьких прошивках этой команды нет
if [ "$TINY" = "1" ] && ! command -v base64 >/dev/null 2>&1; then
	pkg_install coreutils-base64 || die "не удалось установить coreutils-base64: нет интернета или места?"
fi
echo "OK"

get_sums
echo "подпись выпуска $RELEASE проверена"

# --- 2. podkop ---
say "2/4 Движок"
# Если GitHub недоступен (или пакеты с него не скачались) — скрипт с зеркала разработчиков podkop.
# Он же ставит движок podkop-engine (новые REALITY-серверы и xhttp). Зеркало собирает телеметрию установки
# (модель роутера, список пакетов, память) — так написано в README podkop. Поэтому сначала спрашиваем.
mirror_ok() {
	[ "$PODKOP_VIA_MIRROR" = 1 ] && return 0
	echo
	echo "podkop можно поставить скриптом с зеркала его разработчиков (mirror.podkop.net)."
	echo "Этот скрипт отправит им модель роутера, список пакетов и объём памяти."
	if [ -t 0 ]; then
		printf 'Продолжить? [y/N] '
		read -r mo_a
		case "$mo_a" in y|Y|yes|д|Д|да|Да) PODKOP_VIA_MIRROR=1; return 0 ;; esac
	else
		echo "Если согласны, запустите установку ещё раз с флагом --podkop-mirror"
	fi
	return 1
}

run_podkop_mirror() {
	mirror_ok || return 1
	if ! fetch_url "$PODKOP_MIRROR" /tmp/podkop-install.sh || ! head -n 1 /tmp/podkop-install.sh | grep -q '^#!/bin/sh'; then
		rm -f /tmp/podkop-install.sh
		return 1
	fi
	echo "ставлю podkop скриптом с зеркала разработчиков podkop (mirror.podkop.net)"
	sh /tmp/podkop-install.sh
	rc=$?
	rm -f /tmp/podkop-install.sh
	return $rc
}

run_podkop_installer() {
	if [ "$major" = 23 ] && [ "$PODKOP_VIA_MIRROR" != "1" ]; then
		echo "официальный установщик podkop не поддерживает OpenWrt 23.05. Лучше обновить роутер до 24.10 или новее"
		run_podkop_mirror || echo "podkop с зеркала не установлен"
	elif [ "$PODKOP_VIA_MIRROR" = "1" ]; then
		run_podkop_mirror || echo "скрипт зеркала завершился с ошибкой"
	elif fetch_url "$PODKOP_INSTALLER" /tmp/podkop-install.sh && head -n 1 /tmp/podkop-install.sh | grep -q '^#!/bin/sh'; then
		if ! sh /tmp/podkop-install.sh || [ ! -x /etc/init.d/podkop ]; then
			rm -f /tmp/podkop-install.sh
			echo "официальный установщик podkop не справился (часто это недоступный GitHub), пробую зеркало podkop"
			run_podkop_mirror || echo "podkop с зеркала тоже не установлен"
		fi
		rm -f /tmp/podkop-install.sh
	else
		rm -f /tmp/podkop-install.sh
		echo "GitHub недоступен, пробую зеркало разработчиков podkop"
		if ! run_podkop_mirror && [ ! -x /etc/init.d/podkop ]; then
			net_diag
			die "не удалось скачать установщик podkop ни с GitHub, ни с зеркала podkop. Пришлите в поддержку текст выше"
		fi
	fi
	[ -x /etc/init.d/podkop ] || die "podkop не установился"
	# Совет разработчика podkop: после установки/обновления очистить кэш LuCI
	rm -rf /tmp/luci-*
}

# sing-box в распакованном виде ~40 МБ, и opkg сверяет свободное место именно с этим размером. Но флеш
# у роутеров (ubifs/jffs2) сжимает файлы, и реально нужно ~20 МБ — с 39 МБ свободных opkg отказывал зря.
# Поэтому sing-box ставим сами до официального установщика (он оставит уже стоящий свежий sing-box):
# обычной установкой, а если opkg отказал только из-за подсчёта места — без этой проверки, но лишь на
# сжимающем флеше и когда свободно не меньше 24 МБ. После установки должно остаться хотя бы 1 МБ.
preinstall_singbox() {
	command -v opkg >/dev/null 2>&1 || return 0
	opkg list-installed 2>/dev/null | grep -q '^sing-box ' && return 0
	opkg update >/dev/null 2>&1
	opkg install sing-box > /tmp/tr-singbox.log 2>&1 && { rm -f /tmp/tr-singbox.log; echo "sing-box установлен"; return 0; }
	if grep -q 'verify_pkg_installable' /tmp/tr-singbox.log; then
		fs=$(awk '$2 == "/overlay" { t = $3 } END { print t }' /proc/mounts)
		free_kb=$(df -k /overlay 2>/dev/null | awk 'NR==2 {print $4}')
		case "$fs" in
			ubifs|jffs2)
				if [ "${free_kb:-0}" -ge 24576 ]; then
					echo "opkg считает место по несжатому размеру sing-box, а на сжимающем флеше ($fs) его хватает. Ставлю без этой проверки"
					if opkg install --force-space sing-box >> /tmp/tr-singbox.log 2>&1 && sing-box version >/dev/null 2>&1; then
						left=$(df -k /overlay | awk 'NR==2 {print $4}')
						if [ "${left:-0}" -ge 1024 ]; then
							rm -f /tmp/tr-singbox.log
							echo "sing-box установлен, свободно во флеше $((left / 1024)) МБ"
							return 0
						fi
						echo "после установки во флеше почти не осталось места, убираю sing-box"
					fi
					opkg remove sing-box >/dev/null 2>&1
				fi
				;;
		esac
	fi
	tail -n 5 /tmp/tr-singbox.log
	rm -f /tmp/tr-singbox.log
	die "не удалось установить sing-box (нужен для podkop): не хватает места во флеше или нет доступа к пакетам OpenWrt"
}

install_tiny() {
	f="tim-core-$CORE.tar.gz"
	if ! fetch_script "$f" "/tmp/$f" || ! gunzip -t "/tmp/$f" 2>/dev/null; then
		rm -f "/tmp/$f"
		net_diag
		die "не удалось скачать движок tim-core ни с GitHub, ни через сервер (или файл не совпал с подписанной суммой). Пришлите в поддержку текст выше"
	fi
	# Модуль ядра для UDP (звонки, игры). Без него всё остальное работает
	if [ ! -e "/lib/modules/$(uname -r)/nft_tproxy.ko" ]; then
		pkg_install kmod-nft-tproxy >/dev/null 2>&1 || echo "модуль для UDP не установился: звонки и игры из списков пойдут напрямую"
	fi
	# На место старого движка новый не поместится: сначала убираем старый
	if is_tiny; then
		/etc/init.d/podkop stop >/dev/null 2>&1
		sleep 2
		rm -f /usr/bin/tim-core
	fi
	if ! tar xzf "/tmp/$f" -C / || ! /usr/bin/tim-core version >/dev/null 2>&1; then
		rm -f "/tmp/$f" /usr/bin/tim-core /usr/bin/podkop /etc/init.d/podkop /usr/bin/sing-box
		die "движок tim-core не запустился: не хватило места во флеше или процессор не подходит"
	fi
	rm -f "/tmp/$f"
	chmod 644 /etc/tim-core/podkop.default /www/luci-static/resources/view/tim-core.js /usr/share/luci/menu.d/luci-app-tim-core.json /usr/share/rpcd/acl.d/luci-app-tim-core.json
	rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache
	/etc/init.d/rpcd reload >/dev/null 2>&1
	ln -sf tim-core /usr/bin/sing-box
	if [ ! -s /etc/config/podkop ]; then
		(umask 077; cat /etc/tim-core/podkop.default > /etc/config/podkop)
	fi
	/etc/init.d/podkop enable
	/etc/init.d/podkop start
	# DNS роутера переключается на движок до полуминуты: дальше скрипты качаются по имени сайта
	for i in $(seq 1 30); do
		sleep 2
		[ "$(uci -q get dhcp.@dnsmasq[0].server)" = "127.0.0.42" ] && nslookup raw.githubusercontent.com 127.0.0.1 >/dev/null 2>&1 && break
	done
	echo "движок $(podkop show_version) установлен, свободно во флеше $(($(df -k /overlay | awk 'NR==2 {print $4}') / 1024)) МБ"
}

podkop_fresh=0
if [ "$TINY" = "1" ]; then
	if is_tiny && [ "$UPDATE_PODKOP" != "1" ]; then
		echo "уже установлен: $(podkop show_version) (обновить: добавьте в конец команды --update-podkop)"
	else
		echo "ставлю tim-core: лёгкий движок вместо podkop и sing-box для роутеров, где они не помещаются"
		install_tiny
	fi
elif [ -x /etc/init.d/podkop ]; then
	old_ver=$(podkop show_version 2>/dev/null | head -n 1)
	if [ "$UPDATE_PODKOP" = "1" ]; then
		echo "сейчас: $old_ver, обновляю официальным установщиком (он может задать пару вопросов; настройки сохраняются)"
		run_podkop_installer
		echo "теперь: $(podkop show_version 2>/dev/null | head -n 1)"
	else
		echo "уже установлен: $old_ver (обновить: добавьте в конец команды --update-podkop)"
	fi
elif [ "$WITH_PODKOP" = "1" ]; then
	echo "podkop не найден, ставлю официальным установщиком (он может задать пару вопросов)"
	# Со скриптом зеркала sing-box не ставим заранее: тогда он сам поставит движок podkop-engine
	[ "$PODKOP_VIA_MIRROR" = "1" ] || [ "$major" = 23 ] || preinstall_singbox
	run_podkop_installer
	podkop_fresh=1
else
	echo "пропускаю (--no-podkop)"
fi

# DNS podkop: DoH 1.1.1.1 вместо стандартного Яндекса (с ним podkop работает хуже).
# Меняем только у свежего podkop или если стоят настройки по умолчанию — свои настройки не трогаем.
if [ -x /etc/init.d/podkop ] && [ "$TINY" = 0 ]; then
	t=$(uci -q get podkop.settings.dns_type)
	s=$(uci -q get podkop.settings.dns_server)
	if [ "$podkop_fresh" = "1" ] || [ -z "$t" ] || { [ "$t" = "udp" ] && [ "$s" = "77.88.8.8" ]; }; then
		uci set podkop.settings=settings
		uci set podkop.settings.dns_type=doh
		uci set podkop.settings.dns_server=1.1.1.1
		uci set podkop.settings.bootstrap_dns_server=1.1.1.1
		uci commit podkop
		echo "DNS podkop: DoH 1.1.1.1"
		pidof sing-box >/dev/null && /etc/init.d/podkop reload >/dev/null 2>&1
	fi
fi

# --- 3. Скрипты ---
say "3/4 Скачиваю скрипты с GitHub ($REF)"
d=/tmp/tr-install
rm -rf "$d"
mkdir -p "$d"
for f in inet-watchdog.sh tim-agent.sh; do
	if ! fetch_script "$f" "$d/$f"; then
		net_diag
		die "не удалось скачать $f ни с GitHub, ни через сервер (или файл не совпал с подписанной суммой). Пришлите в поддержку текст выше"
	fi
	if ! head -n 1 "$d/$f" | grep -q '^#!/bin/sh' || ! sh -n "$d/$f"; then
		die "$f скачался повреждённым, попробуйте ещё раз"
	fi
done
echo "OK"

# --- 4. Установка ---
say "4/4 Устанавливаю сторожа интернета и агента"
sh "$d/inet-watchdog.sh" install || die "сторож не установился"
echo
conf_val() { sed -n "s/^$1=\"\([0-9a-f]*\)\"\$/\1/p" /etc/tim-agent/config 2>/dev/null | head -n 1; }
LINK=""
if [ -z "$CODE" ] && [ -n "$(conf_val TOKEN)" ]; then
	# Роутер уже привязан: остаётся на своём сервере, только обновляем скрипты
	old_server=$(sed -n 's/^SERVER="\(http[^"]*\)"$/\1/p' /etc/tim-agent/config | head -n 1)
	SERVER=${old_server:-$SERVER}
elif [ -z "$CODE" ]; then
	# Кода из кабинета нет: придумываем свой и в конце показываем ссылку. Прежний код повторной установкой не меняем
	LINK=link
	[ "$(conf_val LINK)" = "1" ] && CODE=$(conf_val INVITE)
	[ -n "$CODE" ] || CODE=$(head -c 32 /dev/urandom | md5sum | cut -c1-16)
fi
ALLOW=$ALLOW sh "$d/tim-agent.sh" install "$SERVER" "$CODE" $LINK || die "агент не установился"
echo "$RELEASE" > /etc/tim-agent/release
rm -rf "$d" "$SUMS" /tmp/tr-install.sh

say "Готово!"
if [ -n "$LINK" ]; then
	echo "Откройте ссылку на телефоне или компьютере и привяжите роутер к своему кабинету:"
	printf '\n  \033[1;34m%s\033[0m\n\n' "$SERVER/link.php?c=$CODE"
	echo "Аккаунт можно создать там же, один роутер бесплатно. Ссылку покажет и команда: tim-agent status"
elif [ -n "$CODE" ]; then
	echo "Через 1-3 минуты роутер появится в кабинете в «Ждут подтверждения». Дайте ему имя и примите."
else
	echo "Роутер уже привязан к кабинету, скрипты обновлены."
fi
echo "Ключ, домены и остальные настройки podkop задаются на странице роутера в кабинете: $SERVER/"
if [ "$podkop_stopped" = "1" ]; then
	printf '\n\033[33m%s\033[0m\n' "Важно: podkop сейчас остановлен. Сразу после привязки задайте ключ на странице роутера, и агент запустит podkop."
fi
