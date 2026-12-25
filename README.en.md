<p align="center"><a href="https://tim-services.ru/router/demo.php"><img src="img/cover.png" alt="Tim-routers: an OpenWrt router with podkop in the browser" width="860"></a></p>

<h1 align="center">Tim-routers</h1>

<p align="center">Manage OpenWrt routers running <a href="https://github.com/itdoginfo/podkop">podkop</a> from a browser.<br>One command on the router, no public IP, no port forwarding.</p>

<p align="center"><a href="README.md">Русский</a> · <a href="https://tim-services.ru/router/demo.php">Demo without registration</a> · <a href="https://github.com/SmokePemoluxe/tim-routers/issues">Issues</a></p>

The dashboard interface is in Russian.

## Install

Log in to the router over SSH and run:

```sh
sh <(wget -O - https://raw.githubusercontent.com/SmokePemoluxe/tim-routers/main/router/install.sh)
```

The installer checks the router, picks an engine, installs the watchdog and the agent, then prints a link. Open the link to add the router to your account. Until you do, the agent sends only a one-time code.

## Features

- **Several routers on one page:** status, latency and failures of every podkop section.
- **Sections and lists:** domains, subnets, ready-made sets, one section through another.
- **Key change with rollback:** the router tests a new key and restores the old one if it fails.
- **Subscriptions:** the router refreshes the server list and leaves a dead server on its own.
- **Kill switch:** chosen domains never open through the regular connection, even if podkop is stopped.
- **Internet watchdog:** restarts WAN and podkop when the connection drops, and the router as a last resort.
- **Notifications** in VK when a router goes offline, comes back or loses its key.

## Requirements

OpenWrt 23.05 or newer. The installer picks the engine:

| Router | RAM | Free flash | Engine |
|---|---|---|---|
| Regular | 128 MB or more | 24 MB or more | podkop and sing-box |
| Weak, MIPS or ARM | 64 MB or more | 6 MB or more | [tim-core](engine/tim-core/README.md), beta |

On real hardware tim-core has been tested on one model so far, Xiaomi Mi Router 4A 100M. Other builds were tested in QEMU.

## Price

One router is free with no time limit. The first 7 days include all features, then a subscription costs 99 RUB per month for 5 routers. Current prices are on [the site](https://tim-services.ru/).

## Privacy

Your traffic does not pass through the service, and it does not sell servers or keys: you bring your own. Keys and subscription links stay on the router. A key typed on the site is kept only until the router applies it. The agent runs only a short list of tasks and cannot run arbitrary commands. [The Russian README](README.md#что-агент-отправляет-сервису) lists every field it sends.

Everything that runs on the router is in this repository under [GPL-3.0-or-later](LICENSE). The website is closed source.

## Is it for you?

It helps if you look after several routers, or one that is behind NAT somewhere else. If you have a single router and are always at home, podkop's own LuCI page may be enough.
