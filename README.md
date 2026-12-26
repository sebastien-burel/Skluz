<p align="center">
  <img src="Skluz/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="128" alt="Skluz icon">
</p>

<h1 align="center">Skluz</h1>

<p align="center">
  Your SSH tunnels, in the Mac menu bar.<br>
  English · <a href="README.fr.md">Français</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/menu-dark.png">
    <img src="docs/images/menu-light.png" width="360" alt="The Skluz menu: two open tunnels and a stopped one">
  </picture>
</p>

*Skluz* is Breton for "canal lock": you open it, you close it, you control what
goes through.

The app is in English and French, and follows the language of your Mac.

## What Skluz does

- **Opens and closes a tunnel in one click**: local (`-L`) or remote (`-R`)
  forwarding, or a SOCKS proxy (`-D`).
- **Uses your SSH setup**: Skluz runs the `ssh` that ships with macOS, with
  your keys, your agent and the aliases of `~/.ssh/config`, which it never
  modifies.
- **Reconnects** a tunnel that drops, if you turn the option on, and can open
  it when the app starts.
- **Keeps tunnels up with nobody logged in**: a system service opens them as
  soon as the Mac boots. Handy for a Mac mini you manage remotely.
- **Answers an assistant** over the MCP protocol: it can check a tunnel and, if
  you allow it, restart it.

## Install

You need **macOS 26.5** or later, on Apple silicon or Intel.

Published versions are in the
[Releases](https://github.com/sebastien-burel/Skluz/releases), signed and
notarized:

- **`Skluz-<version>.pkg`**, recommended: installs the app the way the system
  service requires.
- **`Skluz-<version>.dmg`**: drag the app to Applications. This is enough for
  session tunnels.

Skluz lives in the menu bar, with no Dock icon.

## Your first tunnel

1. Click the Skluz icon, then **New Tunnel**.
2. Give it a name, choose its type, and enter the server and ports. An alias
   from `~/.ssh/config` is enough as the server.
3. Click **Test**, then **Save**.

Skluz never asks for or stores a password: the connection has to work with an
SSH key.

## Two modes

| | Session | System |
|---|---|---|
| Opened by | the app | a service started with the Mac |
| With nobody logged in | no | yes |
| Types | `-L`, `-R`, `-D` | `-L` |
| Keys | yours and the SSH agent | a dedicated key, to be restricted on the server |
| After a drop | five attempts, if the option is on | keeps trying forever |

The system service is turned on in the settings and needs an administrator
account. Its `skluz` command reports on its tunnels, over SSH too:

```sh
skluz status    # table of the System tunnels
skluz check     # exits 0 if every enabled tunnel is up
```

Full guide: [docs/SKLUZD.md](docs/SKLUZD.md).

## Control it from an assistant

The app contains an MCP server, **off by default** and reachable only from this
Mac. Once on, it lets an assistant list the tunnels, check that they carry data
and read their log. Starting, stopping and restarting need a further
permission. An assistant can never create or modify a tunnel, nor touch the
keys.

Setup, commands and troubleshooting: [docs/MCP.md](docs/MCP.md).

## Security

- Skluz never goes through a shell: arguments are passed straight to
  `/usr/bin/ssh`.
- A host key that has changed blocks the connection.
- The system service runs as root. It accepts only predefined ssh options and
  host keys you have approved.
- Its dedicated keys have no passphrase, since they are used before anyone logs
  in. Skluz gives you the `authorized_keys` line that limits each one to its
  own tunnels.

## Build

With Xcode 27, and no external dependency:

```sh
git clone https://github.com/sebastien-burel/Skluz.git
cd Skluz
xcodebuild -project Skluz.xcodeproj -scheme Skluz -configuration Release \
  -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
open build/DerivedData/Build/Products/Release/Skluz.app
```

This build handles session tunnels. System mode requires an app signed by
Haruni: the service refuses any other signature.

Tests:

```sh
swift test --package-path SkluzCore
```

## Uninstall

- **With the system service**: Settings → Uninstall →
  **Uninstall Skluz…**, or the
  `Skluz-Uninstall-<version>.pkg` package.
- **Without it**: quit Skluz and move the app to the Trash.

Session tunnels stay in `~/Library/Application Support/Skluz`.

## Documentation

- [System service and the `skluz` command](docs/SKLUZD.md)
- [Assistants (MCP)](docs/MCP.md)
- Design documents, in French: [app](PLAN_SKLUZ.md),
  [system service](docs/PLAN_SKLUZD.md), [MCP server](docs/PLAN_MCP.md)

## License

[MIT](LICENSE). © 2026 Haruni SAS.
