# 07. A fake gateway to drive state transitions

**Done.** `f29460b`. Where every item stands: [README](README.md).

Rank 7 · P1 as an enabler · Depends on: nothing · Diff: `support/` (new, dev
only) · Ranked seventh because it keeps no connection, but it is what makes
items 01 through 06 verifiable, so it runs in parallel with them.

## Why it exists

There is no CI, no test framework, and no dependency manifest in this repo; the
only existing check is `bash -n`. Every mechanism in this plan is a state
transition that IB's edge will not reproduce on demand: a silent drop-off, a 503
during an IB restart, a competing session, an `ssoExpires` value that is about to
expire. Driving those live means burning real login attempts, waiting on real
token lifetimes, and still not being able to reproduce the wedged JVM case
reliably.

So: a stand-in gateway that answers the five endpoints the cycle uses, with a
scripted scenario, plus stand-ins for the gateway process and the login helper.
Nothing new enters the image: `dockerfile` copies `scripts/` and the jar, so
`support/` never ships, and the fake runs on the host's `python3`, which is
deliberately not installed in the image.

## Pieces

```
support/
  fake_gateway.py      # stdlib only, the five endpoints plus a control API
  scenarios/*.json     # one scripted timeline per case
  fake_login.sh        # stands in for java -jar ibcp-login.jar
  drive.sh             # sources the libs, runs _run_ibcp against the stubs
  run_case.sh          # NAME SECONDS: wire up, run, kill, diff the log
  cases/*.expected     # log lines each scenario must and must not contain
  lint.sh              # bash -n over scripts/*.sh
```

### `support/fake_gateway.py`

`http.server` on `127.0.0.1:$IBCP_LISTEN_PORT`, no third-party imports. Serves
only what the cycle calls:

| Endpoint | Behavior |
|---|---|
| `GET /v1/api/iserver/auth/status` | the scripted response for the current tick |
| `POST /v1/api/tickle` | scripted body, carries `ssoExpires` and `session` |
| `POST /v1/api/logout` | `{"status":true}`, and clears the competing flag |
| `GET /v1/portal/sso/validate` | scripted `RESULT` |
| `POST /v1/portal/iserver/reauthenticate` | scripted: accepted and the session becomes authenticated, or 401 |
| `GET /__ctl/tick`, `POST /__ctl/scenario` | read the tick, load a scenario by name |

A scenario is a list of steps, each one advancing on every status call:

```json
{
  "name": "drop-then-revive",
  "steps": [
    { "status": [200, {"authenticated": true, "connected": true,
                       "competing": false, "ssoExpires": 2700000,
                       "session": "s1"}] },
    { "status": [200, {"authenticated": true, "connected": true,
                       "competing": false, "ssoExpires": 60000,
                       "session": "s1"}] },
    { "on": "reauthenticate", "then": { "authenticated": true,
                                        "connected": true, "competing": false,
                                        "ssoExpires": 2700000,
                                        "session": "s2" } }
  ]
}
```

The fake must also be able to *stop answering*: a step of `{"code": 500}`,
`{"code": 503}`, and `{"hang": true}` (never reply, so curl's `--max-time` fires)
plus one that closes the connection without a response, which is how a wedged JVM
looks to curl. Item 04's `SIGSTOP` test stays the live check for that.

### `support/fake_login.sh`

Stands in for `"$IBCP_JAVA_BIN" $IBCP_JAVA_OPTS -jar "$IBCP_LOGIN_JAR" ...`
(scripts/_run_ibcp.sh:98-101): read the two stdin lines, assert both are
non-empty, **never** echo them, POST to `/__ctl/scenario` to flip the fake to
authenticated, sleep 1, exit with `FAKE_LOGIN_RC`. That makes `_login_ibcp`'s
exit-code handling (scripts/_run_ibcp.sh:110-121) directly testable: 0 accepted,
1 refused, 2 second factor, 3 unknown.

`IBCP_LOGIN_JAR` only has to be a file that exists, so `support/dummy.jar` (any
bytes) is enough.

### `support/drive.sh`

Sources `_env.sh`, `_utils.sh`, `_session.sh`, `_run_ibcp.sh` and calls
`_run_ibcp` directly. Sourcing instead of running `manager.sh` skips the
timezone `sudo`, the socat start, and the download, which are all outside what is
being tested. `IBCP_PORT=off` is set so nothing needs socat. Until item 01
creates `_session.sh`, `drive.sh` sources only the files that exist, so this item
can start today.

It builds a disposable gateway tree, since `_generate_ibcp_conf` only writes
inside `$IBCP_DIR` and `_install_ibcp` only looks for `$IBCP_DIR/bin/run.sh`:

```bash
DEV_DIR="${TMPDIR:-/tmp}/ibcpa-dev-gateway"
mkdir -p "$DEV_DIR/bin" "$DEV_DIR/root"
printf '#!/bin/sh\nwhile :; do sleep 60; done\n' > "$DEV_DIR/bin/run.sh"
chmod 755 "$DEV_DIR/bin/run.sh"
```

`$DEV_DIR` is user-owned, so `_write_conf_text`'s plain redirect succeeds and no
`sudo` is involved. The tree is disposable and never committed.

### `support/run_case.sh`

`run_case.sh NAME SECONDS`: start `fake_gateway.py` with the scenario, start
`drive.sh` with a captured log, wait `SECONDS`, kill both, then diff the log
against `cases/NAME.expected`. Expected files hold `must` and `must not`
patterns, one per line:

```
must: session is authenticated, gateway is ready
must: the session was revived without logging in
must-not: logging in as
must-not: IB_PASSWORD
```

The `must-not: IB_PASSWORD` style checks are the reason for the pattern file
rather than a hand-typed grep: every scenario asserts the secret never reached
the log, which is AGENTS.md's first gotcha and is otherwise easy to regress.

## Why the stubs are enough

The three things the cycle depends on outside bash are a process it can poll, a
login helper with an exit code, and an HTTP endpoint. Each gets a one-file stub,
so `_maintenance_cycle` runs unmodified and end to end: `_ibcp_is_running`
polls the stub `run.sh`, `_login_ibcp` runs `fake_login.sh` through the same
argv, `_ibcp_request` talks to the fake over the real `_ibcp_request`. The
`_sleep` behavior is real too, so scenario runtimes are short only because the
intervals are set small, never because a wait was removed:

```bash
export IBCP_LOGIN_POLL_INTERVAL=1 IBCP_SESSION_POLL_INTERVAL=1 \
       IBCP_REAUTH_WAIT=1 IBCP_STATUS_RETRIES=2 IBCP_CURL_TIMEOUT=2
```

## What it cannot test

- Whether IB accepts the digests the helper produces. That is item 02's live
  experiment and nothing else.
- Whether `ssoExpires` means what item 05 assumes, and whether `reauthenticate`
  really revives a session. The fake can only echo whatever the measurement said.
- A real wedged JVM, since a fake that hangs is not the same as a JVM frozen
  mid-request. Item 04's `SIGSTOP` run is the live check.
- Anything about socat's forwarding, the download and unzip path, the timezone
  switch, or the conf the gateway actually loads. Item 08 covers socat
  separately because the fake cannot see the proxy at all.

## Acceptance

```bash
support/lint.sh
support/run_case.sh happy 20
support/run_case.sh drop-then-revive 40
support/run_case.sh edge-503 40
support/run_case.sh competing 40
support/run_case.sh unresponsive-recycles 60
support/run_case.sh login-refused 40
support/run_case.sh wedged-login-timeout 40
```

One per row of item 03's table, plus the two live-only rows. Each must print
`PASS` and exit 0, and `git status` must stay clean afterwards, so no case may
write inside the repo.

## Invariants

`support/` stays out of the image, so `dockerfile` must not gain a `COPY support`
line. Nothing in `support/` may be sourced by `scripts/`, in either direction. No
credential ever appears in a scenario file, a fixture body, or a fake log. The
harness must not require a JDK, a JVM, `docker`, or `sudo`.

## Open questions

- `python3` on the dev host is assumed (macOS ships it or a developer has it); if
  that is not acceptable here, the fake can be a second `socat`-driven shell
  listener, which is uglier but keeps the repo's runtime story unchanged.
- Decided in item 11: kept. AGENTS.md's "Rules that break silently" is a list of
  regressions a scenario would have caught, and the cases are the only executable
  version of them.
