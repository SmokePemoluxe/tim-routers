#!/bin/sh
# Собрать tim-core для роутеров: router/tim-core-<архитектура>.tar.gz (его ставит router/install.sh).
# Нужен ровно Go 1.27.5 (переменная GO или команда go): с ним сборка повторяется байт в байт.
# Запускать из корня репозитория. OUT задаёт другую папку для архивов, чтобы сравнить их с теми, что в router/.
set -e
GO=${GO:-go}
out=${OUT:-$PWD/router}
export GOTOOLCHAIN=local GOFLAGS=
case "$("$GO" version)" in *" go1.27.5 "*) ;; *) echo "нужен Go 1.27.5, сейчас: $("$GO" version)" >&2; exit 1 ;; esac
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
build() { # архитектура OpenWrt, переменные Go
	arch=$1
	shift
	mkdir -p "$t/$arch/usr/bin" "$t/$arch/etc/init.d" "$t/$arch/etc/tim-core" \
		"$t/$arch/www/luci-static/resources/view" "$t/$arch/usr/share/luci/menu.d" "$t/$arch/usr/share/rpcd/acl.d"
	(cd engine/tim-core && env CGO_ENABLED=0 GOOS=linux "$@" "$GO" build -tags with_utls -buildvcs=false -trimpath -ldflags "-s -w -checklinkname=0" -o "$t/$arch/usr/bin/tim-core" .)
	cp engine/tim-core/files/podkop "$t/$arch/usr/bin/podkop"
	cp engine/tim-core/files/podkop.init "$t/$arch/etc/init.d/podkop"
	cp engine/tim-core/files/podkop.default "$t/$arch/etc/tim-core/podkop.default"
	cp engine/tim-core/files/luci/tim-core.js "$t/$arch/www/luci-static/resources/view/tim-core.js"
	cp engine/tim-core/files/luci/menu.json "$t/$arch/usr/share/luci/menu.d/luci-app-tim-core.json"
	cp engine/tim-core/files/luci/acl.json "$t/$arch/usr/share/rpcd/acl.d/luci-app-tim-core.json"
	tar -C "$t/$arch" --owner=0 --group=0 --numeric-owner --sort=name --mtime='2026-01-01' --mode=755 -cf - usr/bin/tim-core usr/bin/podkop etc/init.d/podkop etc/tim-core/podkop.default \
		www/luci-static/resources/view/tim-core.js usr/share/luci/menu.d/luci-app-tim-core.json usr/share/rpcd/acl.d/luci-app-tim-core.json |
		gzip -9n > "$out/tim-core-$arch.tar.gz"
	ls -l "$out/tim-core-$arch.tar.gz"
}
# Программная арифметика везде: у слабых роутеров блока для дробных чисел часто нет
build mipsel_24kc GOARCH=mipsle GOMIPS=softfloat # MediaTek MT7620, MT7621, MT7628
build mips_24kc GOARCH=mips GOMIPS=softfloat     # Atheros и Qualcomm: AR9xxx, QCA9xxx
build arm GOARCH=arm GOARM=7,softfloat           # Qualcomm IPQ40xx, Broadcom, MT7623
build aarch64 GOARCH=arm64                       # MediaTek Filogic, MT7622, Qualcomm IPQ60xx и IPQ807x
