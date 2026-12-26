# Controlling tunnels from an assistant (MCP)

English · [Français](MCP.fr.md)

Skluz can answer an assistant installed on this Mac, such as TyKaoz, over the
MCP protocol. The model can then list, check and, if you allow it, start, stop
and restart your **existing** tunnels. It cannot create or modify any, nor
touch the keys.

The server lives in the menu bar app: **Skluz must be running**. It stays off
until you turn it on, and an update never turns it on. The design choices are
in [`PLAN_MCP.md`](PLAN_MCP.md), in French. The commands and the answers
given to the assistant are in English, whatever the language of the app.

## Turn it on

1. Settings → **Assistants (MCP)** → **Let an assistant see the tunnels**.
2. Copy the **token** right away: it is shown only once.
3. Choose the access:
   - **Read only** (the default): list, check, read the log;
   - **Read and control**: also start, stop and
     restart.

A change of access applies from the next request on.

## Connect TyKaoz

In TyKaoz, Settings → **« Connecteurs »** → « Ajouter un connecteur » (Add a
connector):

| Field | Value |
|---|---|
| « Nom » (name) | `Skluz` |
| « Adresse » (address) | `http://127.0.0.1:8820/mcp` |
| « Jeton d'accès » (access token) | the token you copied |

Write `127.0.0.1`, not `localhost`: with `localhost`, another program could
receive the token.

- Changing the access in Skluz changes the list of commands. When TyKaoz reads
  it again (when it starts, or with « Actualiser la liste des outils », refresh
  the tool list), it suspends the connector until you click « Accepter les
  changements » (accept the changes).
- Control commands ask for your approval on every call, unless you choose
  « Toujours pour cet outil » (always for this tool).
- Each command has its own switch in the connector's settings.

## Commands

| Command | Effect |
|---|---|
| `list_tunnels` | Name, mode, state, port, destination, uptime, last error |
| `check_tunnel` | Opens a connection through the tunnel and tells whether it carries data |
| `tunnel_logs` | Latest lines written by ssh (200 at most) |
| `start_tunnel` | Starts a stopped tunnel |
| `stop_tunnel` | Stops a tunnel |
| `restart_tunnel` | Restarts a tunnel that is running, failed or reconnecting; refuses a stopped one |

For a **System** tunnel, starting and stopping are lasting: the state you asked
for survives a reboot. Controlling these tunnels, and reading their log, takes
an administrator account.

## What the model sees

The names, states, ports, servers and destinations of the tunnels. Never the
key, the user or the ssh options, **unless ssh itself writes them** in an error
or in its log. With an online model, these answers go to its provider.

Part of the log comes from the remote server. Skluz quotes it after ">", cleans
it and limits its length, but it remains text written by a third party.

## Revoke or replace the token

Settings → Assistants (MCP) → **Regenerate…**: the old token
is refused at once. In TyKaoz, remove the connector, then add it again with the
new token; "always" approvals have to be given again.

To cut off all access, turn off **Let an assistant see the tunnels**.

Skluz keeps only the fingerprint of the token, in
`~/Library/Application Support/Skluz/mcp.json`. A lost token cannot be
recovered: generate another one.

**Port already taken.** If the menu shows "Port 8820 is already taken by another
program", that program may have received the token. Find it with `lsof`, stop it, then **regenerate
the token**. Clicking **Try Again** alone would keep the old one.

**Change the port.** Quit Skluz, edit `port` in `mcp.json` (stay below 49152),
start Skluz again, then add the connector again in TyKaoz.

## From another Mac

Skluz listens on this Mac only, and no setting changes that. To reach it from
elsewhere, use an SSH tunnel opened **from the other Mac**:

```sh
ssh -N -L 127.0.0.1:8821:127.0.0.1:8820 user@mac-running-skluz
```

The address to give TyKaoz on the other Mac is then
`http://127.0.0.1:8821/mcp`. Port 8821 avoids a conflict if Skluz runs there
too. Skluz must be running on the first Mac, so someone must be logged in there.

## Troubleshooting

```sh
# Who listens on the port? Expected: Skluz, on 127.0.0.1 only
lsof -nP -iTCP:8820 -sTCP:LISTEN

# Without a token: 401 expected
curl -s -o /dev/null -w '%{http_code}\n' --noproxy '*' http://127.0.0.1:8820/mcp

# Calls received: command, tunnel, result (neither the token nor the answers)
/usr/bin/log show --last 1h --info \
  --predicate 'subsystem == "net.haruni.skluz" AND category == "mcp"'
```

A complete call, leaving the token neither in the shell history nor in the
process list:

```sh
read -rs TOKEN      # paste the token, then press Return
printf 'Authorization: Bearer %s' "$TOKEN" |
curl -s --noproxy '*' http://127.0.0.1:8820/mcp -H @- \
  -H 'Content-Type: application/json' -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: tools/call' -H 'Mcp-Name: list_tunnels' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_tunnels","arguments":{},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}'
unset TOKEN
```

| Symptom | Cause and remedy |
|---|---|
| Connection refused | Skluz is not running, or the access is off. |
| 401 | Token missing, wrong, or replaced since. |
| 403 | Request from a web page, or an address other than `127.0.0.1` or `localhost`. |
| 400 | Client using an older MCP revision: Skluz speaks 2026-07-28. |
| "is not allowed: Skluz only grants reading" | Choose **Read and control** in the settings. |
| "One control command at a time" | Wait for the previous one to answer. If it takes more than a minute, restart Skluz. |
| "The system service does not run the version of the app yet" | Update in progress: try again. Otherwise, see [`SKLUZD.md`](SKLUZD.md). |
| "mcp.json is unreadable" | The access stays closed; turning it on again creates a new token. |
| TyKaoz suspends the connector | The list of commands changed, often after a change of access: review it, then accept. |
