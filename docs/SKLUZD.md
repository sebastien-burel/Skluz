# skluzd — System tunnels with nobody logged in

English · [Français](SKLUZD.fr.md)

`skluzd` is the system service of Skluz. Started by launchd as root as soon as
the Mac boots (after FileVault is unlocked, before anyone logs in), it opens and
watches the tunnels in **System** mode. The menu bar app controls
it over XPC; the `skluz` command reports on it over SSH. An assistant can also
act on these tunnels, through the app: see [`MCP.md`](MCP.md).

Tunnels in **Session** mode are still handled by the app, as in v1.

## How it works

| Item | Role |
|---|---|
| `Skluz.app/Contents/MacOS/skluzd` | The daemon, started by launchd (root, `KeepAlive`). |
| `Skluz.app/Contents/Library/LaunchDaemons/net.haruni.skluzd.plist` | launchd declaration, registered by the app through `SMAppService`. |
| `Skluz.app/Contents/Helpers/skluz` | Status command, linked from `/usr/local/bin/skluz`. |
| XPC `net.haruni.skluzd.xpc` | Accepts only Skluz and `skluz` signed by the Haruni team; changes are reserved to administrators. |

The daemon runs ssh only with a whitelist of options (`-F /dev/null`,
`BatchMode`, `StrictHostKeyChecking=yes`, dedicated key, listening on
`127.0.0.1`…): no free-form option can be passed to it.

If its files are poorly protected (owner other than root, permissions too wide,
symbolic link), it **keeps running but opens no tunnel**, and shows the command
that fixes it in the menu and in `skluz status`.

## Files

```
/Library/Application Support/Skluz/      root:wheel 755
├── tunnels.json                          root:wheel 600   System tunnels
├── keys/                                 root:wheel 700   dedicated keys (600, .pub 644)
├── known_hosts                           root:wheel 644   approved host keys
└── runtime.json                                           PIDs of the ssh processes, to adopt them again
/usr/local/bin/skluz                      → /Applications/Skluz.app/Contents/Helpers/skluz
```

## Requirements

- Skluz in **`/Applications`**, **owned by root**: launchd remembers where the
  app is, and an app the user can modify would let someone slip in another
  `skluzd`, run as root. The service refuses to be turned on otherwise.
- An **administrator** account to control the service.
- **A graphical session, once**, to approve the service in System Settings (on
  a Mac mini: a VNC connection). After that, no session is needed.
- To start with nobody logged in: FileVault unlocked over SSH.

## Install

With the **`Skluz-<version>.pkg`** package (signed and notarized): double-click
it in the Finder, or over SSH:

```sh
sudo installer -pkg Skluz-<version>.pkg -target /
open /Applications/Skluz.app        # in a graphical session, the first time
```

The package installs the app in `/Applications`, owned by root and
write-protected, as the system service requires: nothing else to do.

<details><summary>Without the package (DMG)</summary>

```sh
sudo ditto /Volumes/Skluz/Skluz.app /Applications/Skluz.app
sudo chown -R root:wheel /Applications/Skluz.app
sudo chmod -R go-w /Applications/Skluz.app
```
</details>

1. Settings → System service → **Turn On**, then allow
   Skluz in System Settings → General → Login Items & Extensions.
2. **Install in /usr/local/bin** for the `skluz`
   command.
3. For each tunnel to keep with nobody logged in: edit it and choose the
   **System** mode, or use **Move Tunnels to System Mode…**.
   - **Dedicated key**: generate one per tunnel and add the
     copied line to `~/.ssh/authorized_keys` on the server. It is restricted to
     that tunnel alone
     (`restrict,port-forwarding,permitopen="…",command="/bin/false"`).
   - **Host key**: fetch the fingerprints, compare them with
     those of the server
     (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`), approve.

## Update

Install the new package, as the first time — over SSH too, on a Mac with nobody
logged in:

```sh
sudo installer -pkg Skluz-<version>.pkg -target /
```

Nothing to quit or turn off: the daemon and the app watch their own binary. As
soon as it is replaced, the daemon exits **without cutting its tunnels**;
launchd then starts the new `skluzd`, which adopts the running ssh processes.
The app relaunches itself from the new bundle. As a last resort, the installed
app also asks a daemon of another version to restart.

Check with `skluz status`: its first line gives the version and build of the
service.

**Exception**: a daemon older than build 43 does not watch its binary. To move
from such a version to a recent one, turn the service off, quit Skluz, replace
the app, start it and turn the service on again.

## Uninstall

There are three ways to remove the system service, the app and
`/usr/local/bin/skluz`. They **keep the system configuration** by default
(reinstalling brings tunnels and keys back):

- **Settings → Uninstall → Uninstall Skluz…**:
  the usual way, when logged in. The system service does the work (no
  password), with or without the configuration.
- **The "Skluz — Uninstall" package (`Skluz-Uninstall-<version>.pkg`)**:
  its pages explain that "Install" here starts the removal; to erase
  everything, "Customize" → *Also erase the system configuration*.
- **Over SSH**:
  ```sh
  sudo skluz uninstall            # asks for confirmation; --yes to skip it
  sudo skluz uninstall --purge    # also erases the system configuration
  sudo installer -pkg Skluz-Uninstall-<version>.pkg -target /   # without --purge
  ```

To remove the service only, use **Settings → System service →
Delete System Service…**, with or without
the configuration: the app stays installed.

Erasing the configuration deletes the dedicated keys: also remove their lines
from `authorized_keys` on the servers. The Session tunnels of each user
(`~/Library/Application Support/Skluz`) are never touched.

Log: `/Library/Logs/Skluz-uninstall.log` (button and package). The button, the
command and the package run the same script, shipped in the app
(`Contents/Resources/skluz-uninstall.sh`); `skluz uninstall` refuses to run it
if the app is not owned by root.

## Troubleshooting

```sh
skluz status                 # table of the System tunnels
skluz status --json
skluz check; echo $?         # 0 if every enabled System tunnel is up
sudo launchctl print system/net.haruni.skluzd | grep -E 'state|pid'
/usr/bin/log show --last boot --info --predicate 'subsystem == "net.haruni.skluzd"'
sudo lsof -nP -iTCP -sTCP:LISTEN | grep ssh
sudo sfltool dumpbtm | grep -B3 -A8 skluzd
```

`skluz` speaks English or French, like the app. The output of `--json` and the
log of the service are always in English.

| Symptom | Cause and remedy |
|---|---|
| `hostKeyUnknown` state | Host key never approved: edit the tunnel, step 2. |
| `hostKeyChanged` state | The key of the server has changed: **approve nothing** before you know why (server reinstalled, or an attack). |
| `Permission denied (publickey)` | The `authorized_keys` line of the dedicated key is missing on the server. |
| Up, but "the server refuses to forward" | The `permitopen` of the key does not match the remote host and port. If one key serves several tunnels to a server, sshd applies only the **first** line of that key: use a single line with several `permitopen` (the editor offers it). |
| Up, but "nothing listens" | Nothing listens on the remote port, on the server side. |
| "configuration refused" banner | Poorly protected files: run the command shown. |
| Turning on: "Operation not permitted" | See "Known pitfalls". |

## Known pitfalls

- **App or daemon running from a bundle that was replaced**: macOS no longer
  links the process to its bundle (turning on is refused: "Operation not
  permitted", status "Missing from the app") and its
  signature can no longer be verified, so XPC is refused ("Couldn't communicate
  with a helper application"). Since build 43, both restart by themselves;
  otherwise, the settings offer **Relaunch Skluz**.
- **Stray copies in LaunchServices** (Trash, Xcode builds): may cause the same
  symptom. Remove them:
  ```sh
  LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  $LSR -dump | awk '/^path:/ {p=$0} /^identifier: +net.haruni.skluz$/ {print p}'
  $LSR -u "<path of a stray copy>"
  $LSR -f /Applications/Skluz.app
  ```
- **`log` in zsh** is a builtin: write `/usr/bin/log`.
- **`lsof` without `sudo`** does not show root's ssh processes: use `sudo lsof`,
  or `skluz status`.
