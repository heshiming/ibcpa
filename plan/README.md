# Session plan: keep the gateway connection up

Goal, in priority order: (1) the connection to IB stays up, (2) recovering it
never puts the account at risk, (3) an operator can tell from outside the
container which state the session is in.

This is a bash port of the mechanisms in IBeam (`tmp/ibeam/`, vendored for
reference at [Voyz/ibeam](https://github.com/Voyz/ibeam), Apache-2.0; Python +
Selenium), v0.5.13 at commit `4a073b6c540f1e5f7cdcc33c6f737bf139cfe5e5`. Only the
*keeping-alive* machinery is ported. The login stays ours:
`java/ibcp-login.jar` does the SRP handshake headless and costs nothing at
runtime, so nothing here needs a browser, a display, or Python.

`tmp/` is untracked scratch, and `.gitignore` now says so. Item 11 moved every
fact worth keeping into AGENTS.md, so nothing outside these files needs
`tmp/ibeam/` to explain itself. The path and line cites in these files are the
audit trail, not a dependency.

## Ranked items

Rank is the file number. Priority is importance to goal (1); execution order is
not the same list, see below.

| # | File | Mechanism | Priority | Depends on |
|---|------|-----------|----------|------------|
| 01 | [01-honest-status-probe.md](01-honest-status-probe.md) | One probe that reports running / session / connected / competing / authenticated instead of a yes-no | P0 | - |
| 02 | [02-credential-free-reauth.md](02-credential-free-reauth.md) | Revive a dropped session with `reauthenticate`, no password, no 2FA | P0 | 01 |
| 03 | [03-recovery-ladder.md](03-recovery-ladder.md) | Escalate cheapest-first per cycle, plus 500/503 from IB's edge as first-class states | P0 | 01, 02 |
| 04 | [04-recycle-unresponsive-gateway.md](04-recycle-unresponsive-gateway.md) | Recycle a JVM that stops answering, or answers and never authenticates | P1 | 01, 03 |
| 05 | [05-refresh-before-expiry.md](05-refresh-before-expiry.md) | Read `ssoExpires` from `tickle` and refresh before the drop, not after | P1 | 02 |
| 06 | [06-competing-session-recovery.md](06-competing-session-recovery.md) | `logout` before relogin when a competing session blocks us | P1 | 01, 03 |
| 07 | [07-offline-gateway-harness.md](07-offline-gateway-harness.md) | Dev-only fake gateway to drive state transitions without credentials | P1 (enabler) | - |
| 08 | [08-keep-published-port-alive.md](08-keep-published-port-alive.md) | Supervise the socat proxy the published port depends on | P2 | 01 |
| 09 | [09-login-pacing-and-lockout.md](09-login-pacing-and-lockout.md) | Escalating backoff, a hard attempt cap, transport failures never counted as refusals | P2 | 03 |
| 10 | [10-health-state-and-observability.md](10-health-state-and-observability.md) | State file plus a `HEALTHCHECK`, so `docker inspect` answers "is it logged in" | P2 | 01 |
| 11 | [11-config-and-docs-rollup.md](11-config-and-docs-rollup.md) | AGENTS.md, env reference, `docker run` example, conf knobs | P3 | all |

## Status

All eleven are implemented, one commit each, in the execution order below. Each
file here carries the same line at the top.

| # | Done in | |
|---|---|---|
| 01 | `757a513` | |
| 02 | `7ca1f8b` | the live login never confirmed the cookie assumption; `G_SESSION_COOKIE` is the hook |
| 03 | `38bfffd` | |
| 04 | `5bcad15` | |
| 05 | `89b85c6` | |
| 06 | `e3c819d` | |
| 07 | `f29460b` | |
| 08 | `7c89a86` | |
| 09 | `6a9c7bb` | no refusal is persisted across containers; `restart: "no"` stands in |
| 10 | `005b9eb` | |
| 11 | the commit that adds this line | item 12 is what the conf check turned up |

## Item 12, open: does the gateway keep the SSO session up itself

`docs/HOW_IT_WORKS.md` records the check. `Config` has four getters no shipped
template uses: `getSsoPing`, `getTickleDelay`, `getTst`, `getTwsBaseURL`, and the
`SsoService` that reads the first three has a `tickleSession` method. So the
gateway may ping the SSO session on its own timer, which would make either
`IBCP_SESSION_REFRESH_AHEAD` unnecessary or the reverse: proof that the poll is
what holds the session up. Needs the defaults, which means a `javap`, and then one
live session long enough to watch a token age out under both settings. Nothing
renders these keys today and `_generate_ibcp_conf` is where they would go.

An hour of a live paper account leans that way on its own: the SSO lifetime ran
down to under a minute, `reauthenticate` was accepted every cycle and never moved
it, and at each end the window restarted itself at ~600s. Nothing in this repo
asked for that renewal, and nothing stopped it. `plan/05` has the log. The
`tickleSession` timer explains it without anything new being true; the check
above is what would confirm it.

## Suggested execution order

`01 → 07 (in parallel) → 02 → 03 → 04 → 05 → 06 → 08 → 09 → 10 → 11`

Item 07 ranks seventh by importance because it keeps no connection itself, but
it is what makes 01 through 06 verifiable: IB's edge will not reproduce a
silent drop-off on demand, and driving it live burns real login attempts.
Item 02 needs one live login to settle its open question, so 01 and 02 are the
two items that cannot be finished offline.

## Why today's cycle is not enough

`_maintenance_cycle` (scripts/_run_ibcp.sh:177) can answer two questions: is the
pid alive, and does `auth/status` say `authenticated:true`. Every silent
drop-off that leaves the process running and the flag true is invisible, and
every recovery goes through the full SRP handshake, which is the one recovery
path that risks the account.

Concrete gaps against IBeam:

- `authenticated:true` is reported as ready even when IB says
  `connected:false` or `competing:true`, which is a connection that is already
  dead to traffic.
- A gateway that answers nothing is retried forever, with no bound and no
  restart. AGENTS.md already records that a wedged but living JVM goes
  unnoticed.
- There is no cheap recovery, so every drop-off spends a password attempt.
- Nothing reads IB's own expiry countdown, so the drop is always discovered
  after the fact.
- 500 and 503 from IB's edge are indistinguishable from "not answering yet",
  but they mean "the upstream session is gone".

## Invariants every item must preserve

These come from AGENTS.md and are easy to break while editing this file. Each
plan file repeats the ones it touches.

- Never echo `$IB_PASSWORD`; report username, status, and body only. It goes to
  the helper over stdin, never argv and never a URL.
- Body-less POSTs need `Content-Length: 0`, and a POST with a body must not
  declare it. Never `-G` on a POST.
- Every wait in the supervising path is `_sleep`, never a foreground `sleep`,
  or `docker stop` waits out a whole poll interval.
- `_sleep` needs the pid: a bare `wait` also waits for the gateway.
- Read pids with `$(cat file)`, never `$(<file 2>/dev/null)`.
- `G_LOGIN_FAILED` stays set across a gateway restart on purpose.
- Keep `$IBCP_ARGS` unquoted in `"$IBCP_EXEC" $IBCP_ARGS`.
- `_info`/`_succeeded`/`_err` are `printf '%b'`, so call sites pass their own
  `\n`.
- New `IB_*` names are operator input, new `IBCP_*` names are internal knobs, and
  every new knob gets a default in `scripts/_env.sh`.
- The only static check is `bash -n`, so every item ends with:

```bash
for f in scripts/*.sh; do bash -n "$f" || echo "FAIL $f"; done
```

## Where the new code lives

New session functions go in `scripts/_session.sh`, a sourced library like the
other `_` files, added to `manager.sh` after `_utils.sh`. That keeps
`_run_ibcp.sh` about process supervision. Function calls resolve at runtime, so
`_session.sh` may call `_ibcp_request` even though `_run_ibcp.sh` is sourced
after it. `scripts/health.sh` (item 10) stays standalone so it can run from
`HEALTHCHECK` without sourcing anything.

## Rejected alternatives

- **Run IBeam beside the gateway.** It means Python, Selenium, Chrome, and a
  virtual display in an image whose only non-Debian payloads today are the JRE
  and this repo.
- **Poll `GET /` or `/v1/api/online-session/state`.** Already ruled out: an
  authenticated gateway still answers 302 to `/sso/Login` for a cookie-less
  client, and the documented online-session route is gone.
- **Add `jq`.** Not in the image, and only four flat fields are read. `grep`
  and `sed` are enough; the alternative is one more Debian package in a
  multi-arch build.
- **A health HTTP server in bash.** Needs a second supervised service. A state
  file plus `HEALTHCHECK` answers the same question for less.
- **Grep the gateway log for disconnect lines.** Fragile against any log format
  change, and the status endpoint already carries the same facts.
- **A session-lifetime knob in the rendered conf.** Neither shipped template
  (`root/conf.yaml`, `root/conf.beta.yaml`) has one, and the drop-off is IB's
  upstream token lifetime, not a gateway idle timeout. Item 11 keeps this open
  and says where to check.
