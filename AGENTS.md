# Working with tim-routers as an AI agent

This file is for agents that help a user install or maintain the service, or that work on this repository.

## Before installing

The installer changes the router, so show the user what it does and get their consent first:

- installs an engine if there is none: podkop with sing-box, or tim-core on weak routers;
- installs an internet watchdog, which may restart WAN, podkop and, as a last resort, the router. If podkop does not start, the watchdog stops it and listed sites open directly, except kill switch domains;
- installs an agent that contacts https://tim-services.ru every 2 minutes. README.md lists what it sends;
- changes podkop DNS to DoH 1.1.1.1 if it still has the default value.

Suggest a backup first: `sysupgrade -b /tmp/backup.tar.gz`, then copy it off the router. It contains secrets.

Check that the router fits. The installer runs the same checks and changes nothing if they fail:

```sh
. /etc/openwrt_release; echo "$DISTRIB_RELEASE $DISTRIB_ARCH"   # 24.10 or newer
awk '/^MemTotal:/{print int($2/1024) " MB"}' /proc/meminfo
df -k /overlay
```

## Install

Run as root in an interactive terminal. The podkop installer asks questions and loops without a keyboard. Then the agent asks what the site may do; without a terminal all extra permissions stay off.

```sh
sh <(wget -O - https://raw.githubusercontent.com/SmokePemoluxe/tim-routers/main/router/install.sh)
```

At the end it prints a link. The user opens it and links the router to their own account. The link gives control over the router until it is used, so do not post it anywhere.

| Flag | Meaning |
|---|---|
| `--no-podkop` | do not install podkop |
| `--update-podkop` | update the installed engine |
| `--tim-core` | use tim-core even on a stronger router |
| `--podkop-mirror` | install podkop with the script from its developers' mirror. It sends them the router model, package list and memory size: ask the user first |
| `--allow LIST` | permissions without questions: `wifi,net,devices,keys`, `all` or `none`. Let the user choose, do not pick `all` for them |
| `--ref TAG` | take the scripts from a tag, signed releases start with v2.26 |

## Check and remove

```sh
tim-agent status
tim-agent report         # the text of the support report, nothing is sent
tim-agent readonly on    # reject all changes from the site
tim-agent sent           # what was sent to the site: sync, event, register, report
tim-agent perms          # what the site may do besides podkop
tim-agent setup          # ask the permission questions again
tim-agent deny keys      # same for wifi, net, devices; "allow" turns on, only from the router
inet-watchdog status
tim-agent uninstall
inet-watchdog uninstall
```

A firmware upgrade that keeps settings removes podkop and sing-box but keeps the agent. Run `/etc/init.d/podkop stop` before it and the install command after it.

Removing both leaves podkop and its settings in place. `podkop uninstall` removes tim-core.

Never print or send proxy keys, subscription links, `/etc/tim-agent/config` or `/etc/config/podkop`: they contain secrets.

## Working on the code

- Scripts run in BusyBox `ash`. Keep them POSIX, use LF line endings and check them with `sh -n`.
- `sh tools/build-core.sh` builds tim-core for all supported CPUs. It needs exactly Go 1.27.5: with it the archives are reproduced byte for byte.
- Files in `router/` are signed: any change needs a new `router/SHA256SUMS.sig` made with the maintainer's key.
- User-facing text is in Russian.
