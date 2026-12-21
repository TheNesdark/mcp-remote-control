# Server operations (F4–F5)

How to enroll agents, manage tokens, read the audit trail, run the server
persistently on the LAN, and understand the safety limits.

How to enroll agents, manage tokens, read the audit trail, and understand
the server's safety limits. All admin commands work whether the server is
running or not — they operate directly on the SQLite registry
(`server/data/mcp.db` by default).

## Enrolling an agent

```sh
bun run admin -- agent add --name PC-01 --tags oficina
# enrolled agent 'PC-01' (id assigned on first connection)
# token: mrc_97LN-ghFBDYaWNNyygs03B_BP_DYIYAJ
# Give this token to the agent (it is shown only once).
```

- Only the token's **SHA-256 hash is stored**; the token itself is shown once
  and cannot be recovered later (use `rotate` if it is lost).
- The agent id is pinned to the token on first `hello`: `--id ag_x` pre-binds
  it, otherwise the server assigns one and the agent persists it in
  `agent.json` for future reconnects.
- A token presented by a **different** agent id is rejected (`token is
  already bound`), so a leaked token cannot enroll a second machine.
- Names of active agents must be unique (needed for unambiguous `agent <name>`
  references); revoke first to reuse a name.

```sh
bun run admin -- agent list
bun run admin -- agent revoke <id|name>   # new connections rejected; live sessions drop at the next heartbeat (~10s)
bun run admin -- agent rotate <id|name>   # prints a new token, old one stops working
bun run admin -- server status            # counts, auth mode, limits, per-agent last-seen
```

## Auth modes

| Mode | How | When |
|---|---|---|
| Shared token (`MRC_TOKEN`, default `dev-token`) | Any agent presenting it is accepted, no registry row | Local dev only |
| Per-agent tokens (`admin agent add`) | Checked against SQLite: unknown / revoked / bound-elsewhere are rejected with `auth_failed` (fatal for the agent, no retry loop) | Production |
| Strict (`MRC_REQUIRE_DB_TOKENS=1`) | The shared token is rejected too | Production lockdown |

Revocation takes effect on new connections immediately; a connected agent is
dropped at its next heartbeat and its reconnect is rejected.

## Audit trail

`server/data/audit.jsonl` (override with `MRC_AUDIT_PATH`), one JSON object
per line, rotated at 10 MB (keeps one `audit.jsonl.1`):

```json
{"ts":"2026-10-16T02:00:00.000Z","actor":"tool","op":"agent_exec","agent":"PC-01","params":{"agent":"PC-01","command":"echo hi"},"ok":true,"durationMs":42}
{"ts":"...","actor":"hub","op":"agent:auth_failed","agent":"PC-99","ok":false,"error":"invalid token"}
{"ts":"...","actor":"admin","op":"agent:revoke","agent":"ag_abc123","ok":true}
```

Recorded: every tool call (operation, agent, sanitized params, outcome,
duration, transferred bytes when applicable), hub connection events
(connect/disconnect/auth failures/revocation drops/heartbeat timeouts), and
admin CLI actions. Secrets in params (`token`, `password`, …) are redacted
and large blobs (e.g. `agent_fs` write content) are truncated to ~1 KB, so
the log stays small. Transfer chunk traffic is internal plumbing and is not
logged per chunk — the enclosing tool call is the single audited entry.

## Limits

| Limit | Default | Env | Behavior |
|---|---|---|---|
| Job timeout | 30 s | `MRC_JOB_TIMEOUT_MS` | Server sends `job.cancel`; agent kills the process tree |
| In-flight jobs per agent | 8 | `MRC_MAX_JOBS_PER_AGENT` | New jobs rejected with `agent_busy` |
| Jobs per agent per rolling 60 s | 120 | `MRC_MAX_JOBS_PER_MIN` | Rejected with `rate_limited` (tool calls; internal transfer chunks don't count) |
| Job output accumulation | 1 MB | — | `truncated: true`, caller should redirect to a file |
| Async job history | 100 entries | `MRC_JOB_HISTORY_MAX` | Finished `agent_exec` async jobs kept for `agent_jobs` (status/list) |
| Async job TTL | 30 min | `MRC_JOB_HISTORY_TTL_MS` | How long a finished async job stays queryable |
| Chunk size | 256 KiB (max 512 KiB) | — | Transfers stay under the WS frame limit |
| Transfer size | 1 GiB | — | `agent_fs_transfer` upload/download |
| Screenshot embed | 8 MB | — | Larger images return `localPath` only |

## The agent comes back by itself

When the hub goes down (a deploy, a restart) it closes every agent socket with
1001 "server shutting down". The agent must come back on its own: nobody is
watching the screen of a remote machine.

The loop used to stop there. `ConnectOnceAsync` returned after the close and
`RunAsync` waited on a semaphore that only a *requested* reconnect (the hub
asking, or the tray button) releases. With the hub down nothing released it:
the process stayed alive, the watchdog saw a live pid and did nothing, and the
machine was unreachable until somebody ran the installer by hand.

Now a session says how it ended: a requested reconnect waits for the request to
be consumed and reconnects at once, any other close retries with the usual
backoff (1 s, then up to 60 s). `agent_diagnose` reports `watchdog`, so "is
anything watching this agent" has an answer. The watchdog mutex is taken with
`WaitOne(0)` and an abandoned mutex is taken over: a watchdog killed with the
session no longer blocks the next one forever.

## Restart procedure

The server is stateless apart from SQLite: stop it, start it again, agents
reconnect on their own with backoff (1 s → 60 s cap) keeping their stable
agent ids, and pending jobs from the old process settle as disconnect errors
on the client side. Agent identities and tokens survive restarts (same
`MRC_DB_PATH`).

## Data layout

Everything lives under one directory, `MRC_DATA_DIR` (default `server/data/`,
`/app/server/data` in the image), so a single mount/backup covers it:

- `mcp.db` — enrolled agents, token hashes, first/last seen
- `audit.jsonl` — audit trail
- `screenshots/` — images received by `agent_screenshot` (streamed by the agent
  and saved on this host). Served read-only to MCP clients at
  `GET /screenshots/<file>` on the MCP HTTP port (Bearer `MRC_TOKEN`,
  `?token=`, or a Cloudflare Access JWT), so a client on another machine can
  `curl` them. Public `downloadUrl` links additionally need `?t=<shareToken>`
  plus `exp` and `sig` (HMAC-SHA256 with `MRC_TOKEN`) and stop working after
  `MRC_SCREENSHOT_URL_TTL_SEC` seconds (default 3600); expired links return
  403 while authenticated downloads still work.

`MRC_DB_PATH`, `MRC_AUDIT_PATH` and `MRC_SCREENSHOT_DIR` can override each path
individually, but they are unnecessary: moving `MRC_DATA_DIR` moves all three.

## Live streams (`/stream/<agent>`)

Watch a machine's screen (or webcam) live in a browser or any MJPEG-capable
player. Served on both faces: the published hub port (8787, for LAN watchers)
and the internal MCP port (8788). Needs the service token:

```sh
open "http://<hub-host>:8787/stream/PC-01?token=$MRC_TOKEN"         # screen, 10 fps
open "http://<hub-host>:8787/stream/PC-01/camera?fps=15"            # webcam
curl -N -H "Authorization: Bearer $MRC_TOKEN" \
     "http://<mcp-host>:8788/stream/PC-01?fps=10&quality=60&maxWidth=1600" > out.mjpeg  # internal face
```

- Query params: `fps` (1-30, default 10), `quality` (1-100, default 60),
  `maxWidth` (160-4096, default 1600; never upscales).
- Agent builds with the `stream` capability capture continuously with ffmpeg
  (`gdigrab` for the desktop, `dshow` for the camera) and push frames over
  their WebSocket; the hub only fans them out, so several viewers share one
  capture. Without ffmpeg the agent falls back to a GDI loop for the screen
  (≤10 fps). Older agents that do not advertise `stream` make the hub poll
  `screenshot` instead (≈5 fps).
- The capture starts when the first viewer connects and stops by itself ~10 s
  after the last one leaves (nothing keeps running in the background). The
  MCP tool `agent_stream` returns the URL including the right parameters.
- An agent paused from the tray refuses streams (409), like it refuses jobs.
- No frames touch the server disk; `stream.frame` messages ride the same
  connection as jobs, capped at 512 KiB per frame (bigger frames are dropped).

## LAN deployment (F5, no VPN)

Posture: plain `ws://` (agents) + `http://` (MCP) on the **trusted local
network**. No Tailscale/VPN — never expose these ports beyond the LAN.
Optional native TLS (`wss://`/`https://`) covers the whole path without a
VPN; see "TLS" below. If you need to reach the server through the public
internet instead of a LAN, use a named Cloudflare tunnel ("Stable URLs").

### TLS (optional, native)

Set `MRC_TLS_CERT`/`MRC_TLS_KEY` (PEM) and both faces serve `wss://` +
`https://`; generate a self-signed LAN cert with the one-liner in
`server/env.example`. Agents accept a self-signed cert via `--tls-insecure`
(or `MRC_TLS_INSECURE=1`), or trust your CA via `NODE_EXTRA_CA_CERTS`.
The MCP HTTP face is plain HTTPS for opencode (add your CA to the client,
or use a real certificate for the hostname).

### 1. Server host (always-on Linux box, static LAN IP)

1. Give the host a stable address: static IP or a DHCP reservation in the
   router (e.g. `192.168.1.50`).
2. Copy this repo to `/opt/mcp-remote-control`, create user `mrc`, install
   Bun for that user, `bun install`.
3. Copy `server/env.example` to `/etc/mcp-remote-control/env` and set at
   least `MRC_HOST=0.0.0.0`, `MRC_TOKEN` (long random value),
   `MRC_REQUIRE_DB_TOKENS=1` and `MRC_MCP_HTTP_PORT=8788`.
4. Install the unit and start it:

   ```sh
   sudo cp server/mcp-remote-control.service /etc/systemd/system/
   sudo systemctl daemon-reload
   sudo systemctl enable --now mcp-remote-control
   sudo systemctl status mcp-remote-control
   ```

   It runs hub (`:8787`) + MCP over HTTP (`:8788`), no MCP stdio.
5. Firewall (server host): allow LAN → TCP 8787 (agents) and 8788 (opencode).
   Example with ufw:

   ```sh
   sudo ufw allow from 192.168.1.0/24 to any port 8787,8788 proto tcp
   ```

   Windows agents need **no** firewall rule (outbound only).

### 2. opencode (any LAN machine, incl. the server host)

Point opencode at the persistent server as a **remote** MCP server instead
of spawning stdio (if your opencode version names these keys differently,
check `opencode mcp add --help`):

```jsonc
{
  "$schema": "https://opencode.ai/config.json",
  "mcp": {
    "servers": {
      "remote-control": {
        "type": "remote",
        "url": "http://192.168.1.50:8788/mcp",
        "headers": { "Authorization": "Bearer <MRC_TOKEN>" }
      }
    }
  }
}
```

Tools behave exactly like the stdio face (same hub underneath). The audit
trail records these calls with `actor: "tool"` like any other.

### 3. Agents

Enroll each machine (`bun run admin -- agent add --name PC-01`, run with the
same `MRC_DB_PATH` the service uses), then install with
`docs/INSTALL-WINDOWS.md`:

```powershell
.\install.ps1 -Server ws://192.168.1.50:8787 -Token mrc_xxxx -Name OFICINA-01
```

## Stable URLs (named Cloudflare tunnel)

`cloudflared tunnel --url` (quick tunnels) mint a **random**
`trycloudflare.com` hostname per process; agents must then be reconfigured
after every server restart. For a permanent free URL, use a named tunnel on
a domain hosted in Cloudflare (free plan): `scripts/hermes-tunnel.sh` wraps
`cloudflared tunnel create/route dns/run` with an ingress for the two faces
(`MRC_WS_HOSTNAME` → hub `:8787`, optional `MRC_MCP_HOSTNAME` → MCP `:8788`)
and documents a systemd unit for the connector. Agents then always connect
to `wss://<your-host>/agent`, no matter how often the server restarts.

### Gemini Custom App via Cloudflare Access Managed OAuth

`cloudflared` alone performs no OAuth — it terminates TLS and forwards to
the origin. The OAuth authorization server is **Cloudflare Access with
Managed OAuth** enabled on an Access application for the MCP hostname
(this deployment: `mcp.hospitalmontelibano.me`, Access app type `mcp`,
reusable email-OTP policy, AUD and email allowlist pinned by default in
`server/src/cf-access.ts`). Tunnel ingress for that hostname points at the
MCP HTTP face (`http://192.168.1.192:8788`; Dokploy publishes host port
8788 for the hub application). Do **not** use Access service tokens for
this: Gemini cannot send `CF-Access-Client-Id/Secret` headers.

> **Access policy gotcha:** `include` rules are OR'd, `require` rules are
> AND'd. Put the allowed **emails** in **Include**, and the One-time PIN
> **login method** in **Require**. Putting `login_method` in `include`
> grants access to *anyone* who authenticates with OTP, regardless of the
> other email rules in that same `include` list. The origin enforces a
> second allowlist (`MRC_CF_ACCESS_ALLOWED_EMAILS`) as defense in depth.

Flow for a Gemini Custom App (`Settings → Connected Apps → Add a custom
app`, URL `https://mcp.hospitalmontelibano.me/mcp` — no manual Client
ID/Secret needed, Gemini registers dynamically via DCR):

1. Gemini calls `POST /mcp` unauthenticated → Access returns `401` with
   `WWW-Authenticate: Bearer …, resource_metadata="https://<host>/.well-known/cloudflare-access-protected-resource/mcp"`.
2. Gemini discovers the authorization server (team domain
   `/.well-known/oauth-authorization-server`) and registers a client
   (DCR; redirect URIs under `oauth-redirect.googleusercontent.com` are
   allowlisted in the app's OAuth configuration).
3. The user authorizes in the browser (email OTP / configured IdP) with
   PKCE; Cloudflare issues an Access JWT (24 h by default here).
4. Gemini retries with `Authorization: Bearer <JWT>` (Access also forwards
   `Cf-Access-Jwt-Assertion`). The hub validates signature (team JWKS at
   `/cdn-cgi/access/certs`), issuer, audience, expiry, a non-empty `sub`
   and an allowlisted `email` (`server/src/cf-access.ts`, wired in
   `mcp-http.ts`/`service.ts`), then serves tools exactly like the LAN
   Bearer-token path.

Notes:

- Prerequisite from Cloudflare: the OAuth client must support RFC 8707
  resource indicators. Verified locally: unauthenticated `401` +
  discovery documents, AS metadata (DCR endpoint, `S256`, refresh grant)
  and a DCR registration with a Google-style redirect URI all succeed.
  Confirm in Gemini Developer Mode (`gemini.google.com/devmode`) before
  relying on it.
- `MRC_CF_ACCESS_TEAM_DOMAIN` / `MRC_CF_ACCESS_AUD` override the pinned
  defaults; setting either empty disables JWT auth (Bearer-only, LAN).
- `MRC_CF_ACCESS_ALLOWED_EMAILS` (comma-separated) overrides the emails
  accepted in the Access JWT; defaults to the two accounts in the Access
  policy. An empty value rejects every Access JWT (the LAN Bearer still
  works).
- `/screenshots/…` also accepts the same Access JWT (or `MRC_TOKEN`), so a
  screenshot `downloadUrl` on `https://mcp.hospitalmontelibano.me` works
  for a browser session authenticated by Access. Public links under
  `/screenshots/` carry `t`, `exp` and `sig` and are rejected with `403`
  after their TTL (`MRC_SCREENSHOT_URL_TTL_SEC`, default 3600 s). The tool
  also embeds the image in the MCP result so vision clients (Gemini) can
  see it directly.

## Self-update (OTA)

`agent_restart` (MCP tool) relaunches the agent detached. With
`updatePath` — the staged new binary, typically uploaded with
`agent_fs_transfer` upload into the same directory as the running exe (see the
`execPath` field in `agent_info`) — it swaps the exe first (rename-self →
move-new-in) and relaunches, then cleans the `.old` file. Typical flow:

```
agent_info            -> read execPath (e.g. C:\rc-agent\rc-agent.exe)
agent_fs_transfer (upload) -> local new exe -> C:\rc-agent\rc-agent.new.exe
agent_restart         -> updatePath=C:\rc-agent\rc-agent.new.exe
agents_list           -> back online in seconds, new version
```

The swap+relaunch runs as a detached `cmd` script, so it works even while
the old process is still running; it also works with the antivirus/AMSI
posture (plain `cmd`, no PowerShell).

## Auto-update (pull on connect)

The server and the agent share **one version** (`shared/version.ts`). The
agent exe is published from `agent-dotnet/` (self-contained win-x64) and placed
where the server can serve it, with `MRC_AGENT_BINARY_PATH` pointing at it; the
SHA256 is **computed at runtime** from that file, so no manual hash is needed.
Since v1.0.49 the Dockerfile builds the agent (.NET 8, win-x64) in a
separate stage and the hub serves it at /agent/latest.exe
(MRC_AGENT_BINARY_PATH=/app/agent/rc-agent.exe). The same stage now builds
the legacy agents (net6, x64 and x86) and the hub serves them at
/agent/legacy.exe and /agent/legacy-x86.exe. The share-based flow
(MRC_AGENT_BINARY_UNC, rc-agent-update.exe) stays as a fallback for machines
that cannot reach the hub's HTTP face. Legacy Windows machines (7/8/8.1)
never install the net8 binary: they update only from their own legacy
source (see "Windows 7 / 8 / 8.1").

Redesplegar the server does **not** touch the agent binaries on the Windows
machines, so agents pull updates themselves when they reconnect:

```
server env                              agent behaviour
MRC_AGENT_LATEST_VERSION (default =     -> welcome announces the version
  shared VERSION, e.g. 0.7.0)
MRC_AGENT_BINARY_PATH=/app/agent/...     -> served at /agent/latest.exe
MRC_AGENT_BINARY_SHA256 (auto-computed  -> verified before swapping
  from the file if unset)
```

On every `welcome` the agent compares `latestAgentVersion` with its own
version and, when the server is strictly ahead, downloads the binary,
**verifies the sha256**, stages it next to the running exe and reuses the
detached swap+relaunch from `agent_restart` (old binary kept as `.old`).

Why pull: after a redeploy nobody is connected yet (agents reconnect with
backoff up to 60 s), so a server-side push at boot would find an empty
roster. Asking on connect covers every case — server restart, PC reboot,
network blip.

### What is the SHA256 for?

`MRC_AGENT_BINARY_SHA256` is the **expected fingerprint** of the agent binary.
When an agent downloads the update it computes the SHA256 of the bytes it
received and compares it to this value. If they differ the swap is aborted, so
a tampered or corrupted download (man-in-the-middle, partial transfer, disk
error) can never replace the running agent. SHA256 is a one-way cryptographic
hash: any change to the binary, even a single bit, produces a completely
different 64-hex-char digest, and it is computationally infeasible to craft a
different file with the same digest.

Safety:
- never downgrades (strictly newer only) and never swaps an unverified file;
- `--no-auto-update` / `MRC_AUTO_UPDATE=0` disables it per machine;
- only standalone executables self-update;
- `MRC_AGENT_BINARY_URL` can point at a CDN instead of the hub (the binary then
  never travels through the server).

Publishing a new agent version:

```sh
# 1. bump shared/version.ts  (e.g. 1.0.49 -> 1.0.50)
# 2. commit + push to master
# 3. scripts/deploy-hub.sh (or application-deploy via Dokploy): the Docker
#    build compiles agent-dotnet for win-x64 (net8) plus the legacy x64/x86
#    builds (net6) and the hub serves them at /agent/latest.exe,
#    /agent/legacy.exe and /agent/legacy-x86.exe.
# 4. agents pick it up on their next reconnect (no env vars to touch).
```

The Docker image builds every agent binary itself, so nothing needs to be
uploaded to the share by hand: net8 and legacy agents all update over HTTP.
The UNC flow remains available as a fallback (see "Windows 7 / 8 / 8.1").

The agent refuses an update whose version is not exactly the one the hub
announces, so a share ahead of the hub is not picked up, and a share behind
it is rejected.

Pitfalls learned the hard way:

- **The agent-builder stage must copy `shared/version.ts`.** The csproj reads
  `../shared/version.ts` to stamp `Version`/`FileVersion`; without it the
  binary is built as `1.0.0` and every agent rejects the OTA
  (`auto-update rejected: the build is 1.0.0, the hub announced X`).
- **One OTA attempt per process.** After a failed attempt the agent only
  retries when its process restarts (reboot, watchdog, `agent_restart`); a
  crash-loop guard allows 3 attempts per version, then it gives up until
  `auto-update-attempts.json` is deleted on the machine.
- **The agent prefers the share over HTTP whenever the hub announces a UNC
  path** (`MRC_AGENT_BINARY_UNC`), with no fallback if that copy fails. Keep
  that env var unset in production: the hub serves `/agent/latest.exe` from
  the very image it deploys, so the hash always matches.

### One binary on the share

`MRC_AGENT_BINARY_UNC` points at `\\192.168.1.191\Hermes\rc-agent-update.exe`
and `scripts/INSTALAR-AGENTE.bat` copies **the same file**. Keep it that way:
with two files on the share one of them stays behind and the installer puts an
old build on the machine. The installer prints the version it copied, read
from the file that was just written.

### Deploying the hub (Dokploy)

Use **application.deploy**, not application.redeploy: `redeploy` reuses the
clone Dokploy made earlier and can deploy an old commit, which shows up as a
hub that announces a version that is not in the repository. `deploy` clones
again.

There is no GitHub webhook for this repository (the hub lives on the LAN and
GitHub cannot reach it), so `autoDeploy` on push never fires: the deploy is
always manual.

### The Java Access Bridge is powerful and fragile

Swing applications are invisible to UIA3, so the agent reads them through the
Java Access Bridge. Two rules keep that from taking the application down:

- the JDK copies `count - startIndex` children into the caller's buffer and
  fills a 256 entry array on its own stack, so a node with more visible
  children than that overflows the stack of the JVM and kills it (an access
  violation in `jvm.dll`). Nodes that big are skipped and logged;
- every walk has a budget (nodes, depth and wall clock) and only one job at a
  time is inside the bridge: the AT thread stops broadcasting while a job is
  using the DLL.

When a bridge call fails, `agent_diagnose` says whether the application is
still alive; "the Java application is no longer running" means the JVM died,
and `hs_err_pid*.log` next to the jar explains why.


### How UIA is driven

UIA is a COM API and its objects belong to the thread that created them. The
jobs arrive on the websocket thread and finish on the pool, so two calls at
once (or one call that awaits in the middle) used to read the tree from a
thread that did not own the automation object. Every property read failed,
the walk swallowed the exception per node and the window came back with
`element_count: 0` as if it had no elements (1.0.47). Now:

- all of `agent_cua_*` runs on **one STA thread**, one job at a time;
- the automation object is created lazily on that thread, never in a static
  initializer (the first thread to touch the class would own it);
- `wait_for` polls with a blocking wait instead of `await`, so it stays on
  that thread;
- every property is read on its own: `AutomationId` (and others) throw
  `PropertyNotSupportedException` on plenty of elements (WinUI, Chrome, the
  desktop), and one of those used to empty the whole tree;
- when UIA cannot read even the root, the call fails with
  `UIA could not read the window: <exception>` instead of returning an empty
  tree. `get_window_state` also carries `uia_error` when a subtree failed.

### The watchdog

The agent is started by the user (HKCU Run key) and by the installer, but
nothing used to bring it back when it died: a crash left the machine
unreachable until somebody walked to it. The agent now starts a **watchdog**,
a second copy of the same executable with `--watchdog` that

- watches the pid of the agent (written in `agent.pid` in the agent's
  directory) and starts it again when it is gone;
- waits 8 seconds before doing so, because an update replaces the executable
  and starts the new one: the agent is alive, with another pid;
- stops when the agent is closed on purpose (the tray writes
  `watchdog.stop`), and never opens a window;
- needs no scheduled task and no administrator rights.

`agent_diagnose` says whether the watchdog is running. `--no-watchdog` turns
it off.

### New tools

| Tool | What it does |
| --- | --- |
| `agent_diagnose` | One call with the state of the agent, the bridge, the Java windows, the recording and the last log lines. |
| `agent_settings` | Reads and writes the name, the hub, the token and the autostart of the agent from the outside. The token is never returned in full. |
| `agent_cua_read_value` | Reads what a field holds (focus, select, copy, read the clipboard, put the clipboard back). The only way to read a Java field. |
| `agent_cua_jab_wait_for` | Waits for an element of a Java application; the UIA `wait_for` cannot see Swing. |
| `agent_cua_clipboard_set_image` | Puts an image in the clipboard. |
| `agent_cua_clipboard_set_files` | Puts files in the clipboard, the way the explorer does it. |

Every CUA call accepts `bridge: "off"` to skip the Java Access Bridge for
that call (some applications crash the JVM when the bridge walks their
tree), and every call that moves the mouse or the keyboard returns the
`steps` it did.

### How the bridge walks a Java window

Two rules, both learned the hard way with GENOMA (1.0.45):

- **Children come from `AccessibleContextInfo.childrenCount` plus
  `getAccessibleChildFromContext`**, one level at a time. The
  `getVisibleChildren` family is not a list of direct children: the JDK
  descends the whole subtree there and returns every descendant in the
  SHOWING state flattened into one list. Walking that list visits the same
  panel under several ancestors (the duplicated panes), spends the node
  budget on repeats and never asks a panel for its own children.
- **The JDK counts as accessible children only the components that
  implement `Accessible`** (`Container.getAccessibleChildrenCount`). A panel
  built out of AWT heavyweights, or one that paints its widgets itself,
  reports zero children and there is nothing to expose: no flag, no API and
  no other bridge changes that. When `childrenCount` says zero on a big box
  the agent probes indexes 0..23 anyway (two misses in a row stop it) and
  logs `children found by index although the count said zero` when the
  counter lied.

GENOMA is a mixed case: the login dialog is plain Swing and the bridge reads
it (USUARIO, CONTRASEÑA, SEDE, buttons), while the workspace panels answer
zero children and have no child HWNDs either, so its tree and forms are
painted by the application and are driven with coordinates.

### Errors with a code

A failure of the agent now carries a stable code and a hint:

```json
{"ok": false, "error": {"code": "jvm_died", "message": "...", "hint": "look for hs_err_pid*.log"}}
```

The codes are `jvm_died`, `bridge_unavailable`, `bridge_hostile`,
`element_not_found`, `window_not_found`, `timeout`, `invalid_args`,
`not_supported` and `internal`.

## Windows 7 / 8 / 8.1 (legacy build)

.NET 8 does not run on Windows 7/8/8.1. The same sources also build against
`net6.0-windows`, the last runtime that supports those systems: the
`LegacyWindows` MSBuild property (`Win7=true` is kept as an alias) switches
the target framework and the package versions (`FlaUI.UIA3` 4.0,
`System.Management` 6.0, `System.Drawing.Common` 6.0), and
`ApplicationHighDpiMode` drops from `PerMonitorV2` to `SystemAware` (8.1 only
has PerMonitor v1, which WinForms does not expose). The `required` attributes
that C# 11 emits are polyfilled in `agent-dotnet/src/Net6Polyfills.cs`
(compiled out on net8). `app.manifest` declares Windows 7, 8, 8.1 and 10/11
as supported OSes, otherwise Windows applies the compatibility shim of the
oldest declared version and the OS version the agent reports is a lie.

.NET 6 officially supports Windows 7 SP1 and 8.1. Windows 8 (NT 6.2) is not
in the support matrix but runs the same build as long as the Universal C
Runtime is installed (KB2999226); 8.1 ships it.

```sh
# 64-bit legacy Windows (the usual case)
dotnet publish agent-dotnet -c Release -r win-x64 --self-contained true \
  -p:EnableWindowsTargeting=true -p:LegacyWindows=true \
  -p:IncludeNativeLibrariesForSelfExtract=true -o out/legacy-x64

# 32-bit legacy Windows
dotnet publish agent-dotnet -c Release -r win-x86 --self-contained true \
  -p:EnableWindowsTargeting=true -p:LegacyWindows=true \
  -p:IncludeNativeLibrariesForSelfExtract=true -o out/legacy-x86
```

`IncludeNativeLibrariesForSelfExtract` matters here: without it
`vcruntime140_cor3.dll` is published next to the exe, and the OTA path only
carries a single file.

The Dockerfile publishes both architectures into the image as
`rc-agent-win7-x64.exe` / `rc-agent-win7-x86.exe` and the hub serves them at
`/agent/legacy.exe` and `/agent/legacy-x86.exe`; nothing goes to the share by
default. If you need the UNC fallback, copy the same files to the share with
the names `INSTALAR-AGENTE-WIN7.bat` expects. **Never point `agent_restart`
with `updatePath`, or the hub's `MRC_AGENT_BINARY_UNC`, at a legacy machine
using `rc-agent-update.exe`**: that is the net8 build and it will not start.

Legacy auto-update goes over the network like the net8 one and uses its own
hub settings, so the net8 build is never pulled. The Dockerfile already
builds both architectures and the image sets:

```sh
MRC_AGENT_BINARY_PATH_LEGACY=/app/agent/rc-agent-win7-x64.exe      # /agent/legacy.exe
MRC_AGENT_BINARY_PATH_LEGACY_X86=/app/agent/rc-agent-win7-x86.exe  # /agent/legacy-x86.exe
```

Overrides (all optional; the UNC flow is the fallback for machines that
cannot reach the hub's HTTP face):

```sh
MRC_AGENT_BINARY_URL_LEGACY=/agent/legacy.exe      # or an absolute URL/CDN
MRC_AGENT_BINARY_SHA256_LEGACY=<sha256>            # only honoured when served
MRC_AGENT_BINARY_UNC_LEGACY=\\192.168.1.191\Hermes\rc-agent-win7-x64.exe
# same three *_X86 variables for 32-bit Windows
```

The agent selects the `*Legacy` sources at build time
(`AutoUpdate.IsLegacyBuild`) and, on 32-bit Windows, the `*X86` triple: a
32-bit machine must never install the x64 exe. It verifies the version
stamped in the binary; a `{version}` placeholder in the legacy UNC is filled
like the net8 one. Without a legacy source it logs the skipped update and
the machine is updated by hand with `INSTALAR-AGENTE-WIN7.bat`.

The first legacy build with network auto-update has to be installed by hand:
older legacy builds disable auto-update at compile time and ignore the new
welcome fields.

The Win7 target also requires SP1, KB2533623 and KB4474419 on the machine.
UIA through FlaUI 4.x has not been validated against a real Windows 7/8 box;
CDP works with Chrome 109, the last Chrome for Windows 7. The legacy build
reports the same version as the net8 one, so the hub cannot tell them apart:
keep the legacy source and the net8 source in sync, and never point a legacy
setting at the net8 exe.
