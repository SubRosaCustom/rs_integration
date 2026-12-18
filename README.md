[![Test](https://github.com/SubRosaCustom/rs_integration/actions/workflows/test.yml/badge.svg)](https://github.com/SubRosaCustom/rs_integration/actions/workflows/test.yml)

# Sub Rosa: Custom RosaServer Integration

`rs_integration` is the server-side integration layer for SRC on RosaServer.

It expects the native SRC server helper libraries to be present separately:
- `require("librosaserver_src_integration")` for item type overrides
- `require("libminiz")` for in-memory ZIP archive creation/extraction used by sync bundling

## TL;DR
If you want SRC clients to actually work on a RosaServer deployment, this module is required.
It owns the server-side transport, sync pipeline, and runtime coordination for SRC.

## What It Does

`rs_integration` is responsible for:

- exposing the SRC server runtime inside RosaServer
- accepting and managing SRC TCP client connections
- sending script indexes and file chunks
- syncing client assets from `clientRoot` (default `subrosacustom`)
- bridging client/server custom events
- syncing custom item types and related metadata
- refreshing synced client content during development

This repository is the server half of SRC. It is not the native client mod, and it is not the standard client Lua implementation (that is [Sub Rosa: Custom Core](https://github.com/SubRosaCustom/core)).

## Runtime Notes

- SRC uses TCP for control/sync and reliable fragmented event datagrams through
  the game's existing UDP socket and port. Protocol 8 supports up to 256 KiB of
  encoded event arguments, selective retries and packet-size fallback. Both
  client and server must upgrade together.
- Server-owned reliable event IDs are allocated per client connection in the unsigned range `0x80000000` to `0xFFFFFFFF` (restarting at `0x80000000` for each session) to avoid client/server ID collisions.
- Hot reload only works between builds that share the current runtime-state layout. `main/src/runtime_state.lua` no longer migrates the camelCase state, client, or TCP-server fields kept by builds older than this change, so restart RosaServer instead of hot-reloading when upgrading from such a build.
- `plugins/srcutils.lua` exposes `/srcwatch`, `/srcdisableplugin`, `/srcenableplugin`, `/srcreloadplugin`, and supports `srcwatch` as an alias.
  `/srcreloadplugin` accepts a synced client plugin file name.
- Internal Lua helpers in this repo are now normalized to `snake_case`; API-facing names are preserved for compatibility with existing configs/plugins.
- The native helper libraries now load as two separate Lua modules: `librosaserver_src_integration` and `libminiz`.

## Project Layout

- `main/src/init.lua` installs the SRC runtime into the server
- `main/src/network.lua` is the entry for the protocol and connection lifecycle; it composes `network_session.lua` (client binding, send queue), `network_handshake.lua` (TCP frame handlers), `network_transfer.lua` (file/bundle streaming), `network_events.lua` (UDP event dispatch) and `network_sync_payload.lua` (custom type sync frames)
- `main/src/config.lua` resolves SRC configuration
- `main/src/runtime_state.lua` owns reload-persistent runtime state
- `main/src/sync_paths.lua` validates and resolves synchronized paths
- `main/src/sync_snapshot.lua` builds synchronized file and bundle snapshots
- `main/src/item_types.lua` owns custom item type sync helpers
- `main/src/watcher.lua` owns the watcher helper used by SRC utility plugins (inotify-driven; a full tree rescan runs only on structure events, watcher errors, and every 30 s as a safety net)
- `plugins/srcutils.lua` owns `/srcrefresh`, `/srcstatus`, `/srcclients`, `/srcwatch`, `/srcdisableplugin`, `/srcenableplugin`, `/srcreloadplugin`, `/srcdumpstate`, and `/srckicknonsrc`
- `plugins/srccShowcase.lua` is an example server plugin

## Testing

Run `cd test && ./test`. The suite boots into a RosaServer runtime and pulls
the pinned `rs_utils` release declared in `test/test`.

## Configuration

This module is configured through `config.src` in the server's Lua config.

Common settings include:

- `enabled`
- `clientRoot`
- `disallowNonSRCPlayers`
- `disableClientTiremarks` (boolean, defaults to `false`; `true` disables SRC tiremarks for connected clients, overriding their local preference)
- `disableResourcePacks` (boolean, defaults to `false`; `true` turns off every local resource pack for connected clients; server-synced files still apply)
- `disableShaderPacks` (boolean, defaults to `false`; `true` turns off custom local shader packs; built-in shaders and a server `shaderpack/` still apply)
- `disableDiscordJoin` (boolean, defaults to `false`; `true` stops connected clients from publishing a Discord join button or invite for this server)
- `hideDiscordDetails` (boolean, defaults to `false`; `true` stops connected clients from showing this server's name, mode, map, and player count in Discord presence)
- `enableRemoteConsole` (boolean, defaults to `false`; `true` lets players granted with `/remoteConsole` read and run the server console from the SRC client. While it is `false`, every client is refused, and grants are kept for when it is enabled)
- `motd` (up to 160 bytes, rendered with the base game's single-byte font atlas when an SRC server is hovered)
- `motdIcon` (path to an exact 32x32 PNG smaller than 5 KiB; relative paths use the server's working directory)
- file transfer limits
- queue limits
- auto-refresh settings
- event retry/timeout settings

For example, set `config.src.disableClientTiremarks = true` in the server Lua config. The setting is sent in `HELLO_ACK`, `INDEX_RES`, and `REFRESH_NOTICE`. Reload the server configuration and use the normal sync refresh flow to apply changes to connected clients. Refreshes whose synced content is unchanged notify no one (`src.refresh()`, `src.refreshSyncFiles()` and `src.reloadClientPlugin()` all check the manifest hash; config reloads still force a notice), and notices are spread over about 3 seconds. Clearing it restores each client's local preference; it does not force tiremarks on. The restriction survives a temporary sync reconnect and is cleared when the server session ends. Clients treat an absent field as `false`.

`disableResourcePacks`, `disableShaderPacks`, `disableDiscordJoin` and `hideDiscordDetails` travel the same way (`HELLO_ACK`, `INDEX_RES`, `REFRESH_NOTICE`), are cleared when the server session ends, and can only restrict a client's own Discord settings, never enable them. Clients publish only a hash of the server's `ip:port` as the join secret, and servers that are not SRC-enabled always show generic presence.

The SRC client console mirrors the server terminal: rs_utils redirects the process's stdout through a pipe, copies every byte straight back to the real terminal from a native thread, and keeps a bounded copy that this module drains each tick. That covers Lua `print`, Lua error reports, and RosaServer and engine messages without depending on RosaServer symbols, so private forks work too. Newly opened consoles receive the last 64 KiB. With an older rs_utils only Lua `print` is mirrored, and a warning is logged. Input runs through the `ConsoleInput` hook like typed terminal input, so the native-only `resetlua` command is not available remotely. Each command is echoed with the sender's name and phone number. The remote console is off unless `config.src.enableRemoteConsole` is `true`; while it is off, every client is refused, whatever its grant. Access is its own grant, independent of admin and moderator status: `/remoteConsole <name/phoneNumber>` (server terminal only; it refuses lines run from a remote console) toggles it for a known account by name or phone number, online or offline (looked up with RosaServerCore's `findOneAccount`, like `/mod`), and grants persist in `remoteConsole.json` in the server working directory. A granted player can read and run any console command, including RosaServerCore's `eval`, which runs arbitrary Lua on the host, and sees everything the terminal shows, such as player addresses. Treat the grant as host access. Grants are checked server-side on every input and every tick; a client that loses access stops receiving output immediately. Console traffic uses sync TCP frames on the bound SRC connection, not Lua events, and everything after the access reply is encrypted. The client sends `CONSOLE_SUBSCRIBE {open}`; the server answers `CONSOLE_ACCESS {canRead, canWrite, error?}` and, when a new session is offered to a reader, adds `identity`, `x25519` and `mlkem` public keys. The client replies `CONSOLE_KEY {x25519, ciphertext}` (hybrid X25519 + ML-KEM-768, keys derived with BLAKE2b), and from then on both sides exchange only `CONSOLE_SEALED {box}` frames (XChaCha20-Poly1305 with in-order counters) carrying `CONSOLE_INPUT {line}`, `CONSOLE_COMPLETE {id, line, tab}`, `CONSOLE_OUTPUT {text}` and `CONSOLE_COMPLETION {id, line?, suggestions}`. A frame that fails authentication, or a second or malformed key, ends the session. The server identity key is created on first use in `remoteConsole.key` (mode 0600) in the server working directory and its fingerprint is printed once to the terminal; the client pins it per server address on first contact and warns when it changes. Keep the key file private; deleting it makes every client see a changed key. Without a crypto-capable rs_utils the console is refused. Output written while `enableRemoteConsole` is off is neither kept nor replayed. Completion uses RosaServerCore's own command registry: suggestions are enabled plugin commands whose name or alias starts with the first word (leading `/` optional, sorted, at most 8, each with `name`, `usage` and `info`), and once arguments follow, the command `hook.autoCompleteCommand` picks. A Tab request also runs the `ConsoleAutoComplete` hook, which calls each command's `autoComplete`, and returns the completed `line`; Completion requests are rate limited per connection (burst of 5, refilling 10 per second; extra requests are dropped) because some callbacks scan every account. Hook errors are logged and the reply carries no line. Only players with write access get completions. Both sides ignore unknown frame types, so protocol version 11 is unchanged, but the plaintext console frames are gone: deploy this module, rs_utils and the client together, or a mismatched peer shows no working console.

`clientRoot` is the server-side directory tree that gets indexed and synced to SRC clients.

Current layout under `clientRoot`:

- `scripts/` contains synced Lua, YAML, and JSON script/runtime files
- `assets/` contains synced client assets such as `.cmo`, `.png`, `.wav`, `.csx`, `.sbc`, and `.sbl`

A flat `clientRoot` (scripts directly under `clientRoot` instead of `clientRoot/scripts`) is no longer indexed; move such files into `scripts/`.

Logical sync paths stay clean:

- scripts are indexed relative to `scripts/`, so the client still sees paths like `main/init.lua`
- assets are indexed relative to `assets/`, so the client still sees paths like `data/model/foo.cmo` or `texture/icon-foo.png`

## Runtime Role

At runtime, `rs_integration` sits in the RosaServer process and delivers the client-side runtime to SRC players.

That typically means:

- `client` is installed on the player's machine
- `rs_integration` runs on the server
- `core` and other synced client scripts live under `clientRoot/scripts`
- synced client assets live under `clientRoot/assets`
- the server syncs those files to the client during join/resync

## Related Repositories

- [`client`](https://github.com/SubRosaCustom/client): Sub Rosa: Custom client mod, as of writing this not public to avoid development of cheats
- [`core`](https://github.com/SubRosaCustom/core): optional (recommended) standard client-side Lua runtime usually synced through this repo
- [`RosaServer`](https://github.com/jpxs-intl/RosaServer)
- [`RosaServerCore`](https://github.com/jpxs-intl/RosaServerCore)
