<p align="center"><a href="https://tim-services.ru/router/demo.php"><img src="img/cover.png" alt="Tim-routers: an OpenWrt router with podkop in the browser" width="860"></a></p>

<h1 align="center">Tim-routers</h1>

<p align="center">Manage OpenWrt routers running <a href="https://github.com/itdoginfo/podkop">podkop</a> from a browser.<br>One command on the router, no public IP, no port forwarding.</p>

<p align="center"><a href="README.md">Русский</a> · <a href="https://tim-services.ru/router/demo.php">Demo without registration</a> · <a href="https://github.com/SmokePemoluxe/tim-routers/issues">Issues</a></p>

## In plain words

Your router gives you Wi-Fi as usual and also does **routing**: it picks a path for every site. Sites from your list go through your own server, everything else opens directly. Phones, laptops and TVs just join the Wi-Fi, with nothing to install on them. You edit the list in a browser instead of typing commands on the router.

You need a router with OpenWrt and your own server key or subscription link.

## What it adds

Tim-routers adds what podkop lacks when a router is far away or when you have several of them: a browser dashboard for sections, keys and subscriptions, a kill switch for chosen domains, a watchdog that restores a lost connection, automatic switching away from a dead server, and a lightweight engine for routers with 64 MB of RAM and 16 MB of flash. The dashboard interface is in Russian.

## Install

Log in to the router over SSH and run:

```sh
sh <(wget -O - https://raw.githubusercontent.com/SmokePemoluxe/tim-routers/main/router/install.sh)
```

The installer checks the router, picks an engine, installs the watchdog and the agent, then prints a link. If the official podkop installer fails, it offers the script from the podkop developers' mirror. That script sends them the router model, the package list and memory size, so it runs only with your consent. Open the link to add the router to your account. Do not share it: whoever opens it first controls the router. Save a backup of the router settings before you start. Until you do, the agent sends only a one-time code.

## Features

- **Several routers on one page:** status, latency and failures of every podkop section.
- **Sections and lists:** domains, subnets, ready-made sets.
- **Section through section:** chain two servers, so one section connects through another. [Details](#section-through-section)
- **Key change with rollback:** the router tests a new key and restores the old one if it fails.
- **Subscriptions:** the router refreshes the server list and leaves a dead server on its own.
- **Kill switch:** chosen domains do not open through the regular connection while podkop is stopped. [How it works](#kill-switch).
- **Profiles:** one shared set of sections, lists and DNS for several routers. You attach each router yourself. Keys are not part of a profile. If someone changes a router locally, the site shows the difference and overwrites nothing.
- **Ready-made setups:** a complete podkop configuration (sections, domains, order, routes) applied in one go. You enter the keys, or choose which key already on the router goes where.
- **Internet watchdog:** restarts WAN and podkop when the connection drops, and the router as a last resort. [What it does](#when-the-internet-goes-down)
- **LAN device checks:** the router pings the cameras, video server or printer you list every 2 minutes, and the service tells you when one stops answering or comes back.
- **Notifications** in VK when a router goes offline, comes back or loses its key.

## Section through section

A section can connect through another section instead of directly from the router. If section "work" goes through "main", its traffic travels router → main server → work server → site. The site sees the address of the work server, and the provider sees a connection to the main server only.

This helps when a server is hard to reach from your provider, or accepts connections only from an address that another of your servers has. To turn it on, open the section on the router page and choose the other section in «Пустить через».

Limits: a section fed by a subscription cannot go through another one yet, only a section with a single key. If the first server goes down, both sections stop working. Latency usually grows.

## Kill switch

When podkop stops or restarts, sites from your lists normally go out directly through the provider. With the kill switch on, the router resolves the domains of that section only through podkop. If podkop is down, they do not resolve and do not open. All other sites keep working.

Limits: it covers domains you typed into the section, not the ready-made sets, subnets or whole devices. Entries podkop does not accept as a domain are skipped, and the site shows them. Devices must use the router for DNS, so a browser or phone with its own DoH or Private DNS bypasses it. An address the device has already cached may stay in use for a while.

The router's DNS has one slot for a servers file. If an ad blocker uses it, the kill switch takes its place and the site warns you.

## When the internet goes down

- **No connection:** the watchdog refreshes WAN. If the break is outside the router, it leaves podkop alone and reboots the router no sooner than after 30 minutes, or an hour if the gateway still answers or the cable is out.
- **Router DNS is silent:** it restarts podkop and DNS, and reboots the router after 5 minutes.
- **podkop does not start:** emergency mode. The watchdog stops podkop, **so sites from your lists open directly through the provider**. Only kill switch domains stay closed. It tries podkop again every 15 minutes.
- **Low memory or LuCI is silent:** it restarts podkop or LuCI, then reboots at most twice in a row.

If reboots do not help, the pauses between them grow up to 6 hours. After podkop restarts, devices are disconnected for a few seconds so they forget old addresses. To turn reboots off, set `ENABLE_REBOOT=0` in `/etc/inet-watchdog.conf`.

**Firmware updates:** run `/etc/init.d/podkop stop`, upgrade OpenWrt with settings kept, then run the install command again. The upgrade removes podkop and sing-box but keeps their settings and the agent.

## Requirements

OpenWrt 24.10 or newer. On 23.05 the official podkop installer does not work, so only the mirror script is left. The installer picks the engine:

| Router | RAM | Free flash | Engine |
|---|---|---|---|
| Regular | 128 MB or more | 24 MB or more | podkop and sing-box |
| Weak, MIPS or ARM | 64 MB or more | 6 MB or more, usually a router with 16 MB of flash | [tim-core](engine/tim-core/README.md), beta |

On real hardware tim-core has been tested on one model so far, Xiaomi Mi Router 4A 100M. Other builds were tested in QEMU.

## Price

One router is free with no time limit. The first 7 days include all features, then a subscription costs 99 RUB per month for 5 routers. Current prices are on [the site](https://tim-services.ru/).

## Privacy

Your traffic does not pass through the service, and it does not sell servers or keys: you bring your own. A key typed on the site waits for the router encrypted and is deleted once the router applies it, or after 24 hours if the router never comes online. The last transmissions can be read in full on the router: LuCI, Services → Тим-роутеры, or `tim-agent sent`. Subscription links and keys then stay on the router and are not part of the regular exchange.

Four things are off until you allow them: Wi-Fi settings, LAN and WAN settings, the list of devices in the local network, and showing keys and subscription links in the dashboard. The installer asks about each one in the console. Later a permission can be turned on only on the router (LuCI, Services → Тим-роутеры, or `tim-agent setup`), while the site can only turn it off. The router enforces this itself. There is one exception: when you update from a version without permissions, the site asks once together with the update, and the router accepts that single answer. Wi-Fi and PPPoE passwords are never sent to the site. Network settings and the device list are stored encrypted, only the latest snapshot. Exported keys require the account password, are encrypted for the browser that asked, and are deleted after 10 minutes. If a LAN or WAN change breaks the connection to the site, the router restores the previous settings; so does a Wi-Fi change after which the network does not start.

LuCI also has a read-only switch that rejects every change from the site.

The agent runs only a short list of tasks and cannot run arbitrary commands. Updates of the agent, watchdog and tim-core are installed only if they are signed with a release key that is stored neither on the site nor on GitHub. podkop is installed and updated by its own developers' installer, which is not signed. The first install trusts GitHub. [The Russian README](README.md#что-агент-отправляет-сервису) lists every field it sends.

Everything that runs on the router is in this repository under [GPL-3.0-or-later](LICENSE). The website is closed source.

## Is it for you?

It helps if you look after several routers, or one that is behind NAT somewhere else. If you have a single router and are always at home, podkop's own LuCI page may be enough.
