# Working with tim-routers as an AI agent

This file is for agents that help a user install or maintain the service, or that work on this repository.

## Before installing

The installer changes the router, so show the user what it does and get their consent first:

- installs an engine if there is none: podkop with sing-box, or tim-core on weak routers;
- installs an internet watchdog, which may restart WAN, podkop and, as a last resort, the router;
- installs an agent that contacts https://tim-services.ru every 2 minutes. README.md lists what it sends;
- changes podkop DNS to DoH 1.1.1.1 if it still has the default value.

Check that the router fits. The installer runs the same checks and changes nothing if they fail:

```sh
. /etc/openwrt_release; echo "$DISTRIB_RELEASE $DISTRIB_ARCH"   # 23.05 or newer
awk '/^MemTotal:/{print int($2/1024) " MB"}' /proc/meminfo
df -k /overlay
```

## Install

Run as root in an interactive terminal. The podkop installer asks questions and loops without a keyboard.

```sh
sh <(wget -O - https://raw.githubusercontent.com/SmokePemoluxe/tim-routers/main/router/install.sh)
```

At the end it prints a link. The user opens it and links the router to their own account. The link gives control over the router until it is used, so do not post it anywhere.

| Flag | Meaning |
|---|---|
| `--no-podkop` | do not install podkop |
| `--update-podkop` | update the installed engine |
| `--tim-core` | use tim-core even on a stronger router |
| `--ref TAG` | take the scripts from a tag or branch |

## Check and remove

```sh
tim-agent status
inet-watchdog status
tim-agent uninstall
inet-watchdog uninstall
```

Removing both leaves podkop and its settings in place. `podkop uninstall` removes tim-core.

Never print or send proxy keys, subscription links, `/etc/tim-agent/config` or `/etc/config/podkop`: they contain secrets.

## Working on the code

- Scripts run in BusyBox `ash`. Keep them POSIX, use LF line endings and check them with `sh -n`.
- `sh tools/build-core.sh` builds tim-core for all supported CPUs. It needs Go 1.24 or newer.
- User-facing text is in Russian.
