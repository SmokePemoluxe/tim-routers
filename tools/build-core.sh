#!/bin/sh
# Собрать tim-core для роутеров: router/tim-core-<архитектура>.tar.gz (его ставит router/install.sh).
# Нужен Go 1.24+: переменная GO или команда go. Запускать из корня репозитория.
set -e
GO=${GO:-go}
out=$PWD/router
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
build() { # архитектура OpenWrt, переменные Go
	arch=$1
	shift
	mkdir -p "$t/$arch/usr/bin" "$t/$arch/etc/init.d" "$t/$arch/etc/tim-core"
	(cd engine/tim-core && env CGO_ENABLED=0 GOOS=linux "$@" "$GO" build -tags with_utls -trimpath -ldflags "-s -w -checklinkname=0" -o "$t/$arch/usr/bin/tim-core" .)
	cp engine/tim-core/files/podkop "$t/$arch/usr/bin/podkop"
	cp engine/tim-core/files/podkop.init "$t/$arch/etc/init.d/podkop"
	cp engine/tim-core/files/podkop.default "$t/$arch/etc/tim-core/podkop.default"
	tar -C "$t/$arch" --owner=0 --group=0 --numeric-owner --sort=name --mtime='2026-01-01' --mode=755 -cf - usr/bin/tim-core usr/bin/podkop etc/init.d/podkop etc/tim-core/podkop.default |
		gzip -9n > "$out/tim-core-$arch.tar.gz"
	ls -l "$out/tim-core-$arch.tar.gz"
}
build mipsel_24kc GOARCH=mipsle GOMIPS=softfloat
