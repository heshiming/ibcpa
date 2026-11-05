# 11. Write it down: AGENTS.md, the env reference, the run example

**Done.** `the commit adding this line`. Where every item stands: [README](README.md).

Rank 11 · P3 · Depends on: all others · Diff: `AGENTS.md`, `plan/*` status
notes, optional `compose.example.yaml`, `.gitignore`

## Why last

Every behavior in items 01 through 10 changes a claim AGENTS.md currently makes.
Left stale, those claims are worse than absent, because the next reader (human or
agent) trusts them: "Supervision is pid-only", "`_wait_for_pid` and `repl` are
unused scaffolding", "the login helper is found at `$IBCP_LOGIN_JAR`", "`_env.sh`
... are sourced libraries". This item is a documentation change with a hard
requirement: after it, no script, comment, or plan file needs to open
`tmp/ibeam/` to know why a mechanism exists.

## AGENTS.md sections to rewrite

**"Gotchas"**, additions, each in the existing voice (the rule, then why):

- Never follow a redirect out of `/v1/portal/*` or `/v1/api/logout`. The gateway
  hands back a redirect into the portal, and that chain ends in a logout for
  anything that is not a browser. Same reason `_login_ibcp` does not follow the
  dispatcher's redirect.
- `curl` with `-s` and a refused connection writes `000` for `%{http_code}` and
  exits 7. Both are checked, because a dead JVM and a proxy that accepts and never
  answers look alike otherwise.
- `authenticated:true` is not the same as usable: IB also answers
  `connected:false` and `competing:true`, and both mean no traffic flows. A
  missing flag reads as false.
- `reauthenticate` only works while the gateway still holds a session, so it must
  be tried before a restart, never after. A restart destroys the session, which is
  why the revival path is the first rung and the last one lost.
- The revival path never runs while logins are cooling down, and no cooldown ever
  blocks a revival: it carries no password, so it cannot lock the account.
- A recycle of a living JVM must call `_kill_ibcp` first, because `_run_ibcp` only
  starts a gateway and the old JVM still holds `listenPort`.
- `Docker HEALTHCHECK` runs `health.sh` without a terminal, so it may not use
  `_info`, `_err`, or anything else that needs working terminfo data.

**"Supervision"**: replace the pid-only sentence. `_maintenance_cycle` now
restarts the gateway on three conditions: the pid is gone, no answer for
`IBCP_UNRESPONSIVE_LIMIT` cycles, or `IBCP_RECOVERY_LIMIT` failed recoveries.
State plainly that a wedged-but-living JVM is now noticed, and how.

**New "Keeping the session up" section**, the ladder as a table (probe state to
action), the two rules (revival always allowed, revival before recycle), and one
paragraph on why `authenticated:true` is not enough. Include the four endpoints
and what each is for: `auth/status` as the sensor, `tickle` for the expiry,
`reauthenticate` for the credential-free revival, `logout` for a competing
session.

**"Login"**, additions: the ladder reaches the handshake last; the optional
`--print-cookie` flag from item 02 and where the digest may live (shell memory,
never a file); and that exit code 2 is an accepted password.

**"Image"**: the `HEALTHCHECK` line, `start-period` reasoning, and
`docker inspect -f '{{.State.Health.Status}}'` as the operator's one-line answer.

**"Commands"**: the `support/` harness, with `support/lint.sh` and
`support/run_case.sh NAME SECONDS` next to `bash -n`, and a note that the harness
needs host `python3` and is never in the image.

## Env reference

One table in AGENTS.md, all `IBCP_*` (runtime input stays `IB_*`), with default,
who reads it, and which item added it:

| Knob | Default | Item |
|---|---|---|
| `IBCP_STATUS_RETRIES` | 2 | 01 |
| `IBCP_REAUTH_WAIT` | 15 | 02 |
| `IBCP_RECOVERY_LIMIT` | 3 | 03 |
| `IBCP_UNRESPONSIVE_LIMIT` | 3 | 04 |
| `IBCP_SESSION_REFRESH_AHEAD` | 900 | 05 |
| `IBCP_LOGOUT_ON_COMPETING` | true | 06 |
| `IBCP_COMPETING_WAIT` | 5 | 06 |
| `IBCP_PROXY_LIMIT` | 3 | 08 |
| `IBCP_LOGIN_MAX_ATTEMPTS` | 5 | 09 |
| `IBCP_LOGIN_RETRY_MAX` | 7200 | 09 |
| `IBCP_2FA_RETRY_INTERVAL` | 3600 | 09 |
| `IBCP_HEALTH_FILE` | /tmp/ibcpa.state | 10 |
| `IBCP_HEALTH_MAX_AGE` | 180 | 10 |

Say which are safe to tune per environment and which are load-bearing
(`IBCP_RECOVERY_LIMIT`, `IBCP_LOGIN_MAX_ATTEMPTS`), and state the invariant that
the loop's worst-case cycle is what `docker stop` waits for, which is why every
wait in that path is `_sleep`.

## Run example

Update AGENTS.md's `docker run` block and add a `compose.example.yaml`:

```yaml
services:
  ibcpa:
    build: .
    ports:
      - "15000:5000"        # 5000 is AirPlay on macOS
    environment:
      TERM: xterm
      IB_TIMEZONE: "America/New York"
      IB_USERNAME: "..."
      IB_PASSWORD: "..."
      IB_LOGINTYPE: "Paper Trading"
    # A supervisor restart resets the login refusal count, and IB's own counter
    # only a manual login resets. An operator, not a restart policy, should be the
    # one deciding to try again.
    restart: "no"
```

The `restart: "no"` comment is the lesson item 09 took from IBeam
(`tmp/ibeam/compose.yaml:9`) and belongs in our docs with our reason attached, not
theirs.

## The conf question, closed with evidence

AGENTS.md documents that `_generate_ibcp_conf` renders the config and that the
bundled `root/conf.ibcpa.yaml` is unused. Anyone adding session machinery will
ask whether a config knob could keep the session alive instead of a poll loop.
Answer it once, with the check recorded:

```bash
# keys the shipped templates know, from an extracted tree
grep -rhoE '^[a-zA-Z0-9]+:' "$IBCP_DIR/root/conf.yaml" | sort -u
# keys the gateway jar actually reads
cd "$IBCP_DIR/root/lib" && for j in *.jar; do unzip -p "$j" 2>/dev/null \
  | strings | grep -aoiE 'autoLogout|sessionTimeout|reauth[a-zA-Z]*|tokenLifetime'; done
```

Record the output in AGENTS.md and the conclusion. The working hypothesis, from
the two shipped templates (`ip2loc`, `proxyRemoteSsl`, `proxyRemoteHost`,
`listenPort`, `listenSsl`, `ccp`, `svcEnvironment`, `sslCert`, `sslPwd`,
`authDelay`, `portalBaseURL`, `serverOptions`, `cors`, `webApps`, `ips`), is that
no session-lifetime knob exists and the drop-off is IB's upstream token lifetime,
which no config can extend. If the grep finds a relevant key, that is a new plan
item, and `_generate_ibcp_conf` is the only place it belongs.

## What happens to the vendored reference

`tmp/ibeam/` is an untracked scratch copy of a third-party Apache-2.0 project, and
every plan file cites it by path and line. Two consequences to close here:

- It is not in git (`.gitignore` does not list it, so `git status` shows it as
  untracked forever). Either add `tmp/` to `.gitignore` or delete the copy, and
  say which.
- Once AGENTS.md carries the facts, no document needs to cite it. Keep the cites
  in `plan/` (they are the audit trail for where each mechanism came from), add
  one line at the top of `plan/README.md` giving IBeam's upstream URL and the
  commit or release the copy came from, and do not let those cites reach
  AGENTS.md or a code comment.

## Plan bookkeeping

- Mark each `plan/*.md` done or abandoned at the top, with the commit that did it.
  A plan file that was partially implemented is worse than a missing one.
- Fold any accepted open question into AGENTS.md and delete it from the plan file,
  so the file's "Open questions" section is always a real list of unknowns.

## Acceptance

```bash
# no claim in AGENTS.md contradicts the scripts
grep -n "pid-only" AGENTS.md                                   # gone or rewritten
grep -n "_wait_for_pid" AGENTS.md scripts/_utils.sh            # still honest
bash -n scripts/*.sh scripts/health.sh
docker build -t ibcpa . && docker run --rm ibcpa --help 2>&1 | head
git status --short                                             # tmp/ handled
```

Read AGENTS.md top to bottom against `scripts/` as it now stands. If a sentence
describes behavior that no longer exists, rewrite the sentence, not the code.

## Invariants

AGENTS.md keeps its voice: lowercase, `•` never, present tense, the rule then the
reason. Keep every credential rule where it already is. No new file outside
`plan/`, `scripts/`, `support/`, and `java/`.

## Open questions

- Decided: committed. It is the only record of why the session machinery is
  shaped this way, and AGENTS.md points here for rationale while keeping the
  operational facts itself.
