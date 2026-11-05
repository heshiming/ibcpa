# 09. Login pacing, caps, and honest refusals

**Done.** `6a9c7bb`. Where every item stands: [README](README.md).

Rank 9 · P2 · Depends on: 03 · Diff: `scripts/_session.sh`,
`scripts/_run_ibcp.sh` (`_login_ibcp`), `scripts/_env.sh`

## Why ninth

This item protects the account rather than the connection. It ranks below every
session mechanism, and above the health file, because it decides what happens
after the mechanisms above fail repeatedly.

Two problems today, one of them a mismatch between the log and the code:

- `_login_ibcp` prints `not retrying for $IBCP_LOGIN_RETRY_INTERVAL s to avoid
  locking the account` (scripts/_run_ibcp.sh:115-117) and sets
  `G_LOGIN_FAILED=true`, but nothing ever logs in again: the probe block is
  guarded by `if [ "$G_LOGIN_FAILED" != true ]`
  (scripts/_run_ibcp.sh:186). A transient refusal leaves the container on
  browser-login-only until someone restarts it.
- Exit code 2 (second factor needed) and exit code 1 (password refused) are
  treated identically (scripts/_run_ibcp.sh:112-117), although IB accepted the
  password in one case and rejected it in the other. IB's own
  `reached_max_login_attempts` arrives through exit 1 via the helper
  (java/src/ibcpa/IbcpLogin.java:166-169), so only that case is a lockout risk.

## Target

Three ideas, kept separate:

| Helper exit | Meaning | Counts toward the cap | Wait |
|---|---|---|---|
| 0 | accepted | resets both counters | `IBCP_LOGIN_POLL_INTERVAL`, then ready |
| 1 | refused, or IB reports the account is locked | yes | doubling cooldown from `IBCP_LOGIN_RETRY_INTERVAL` to `IBCP_LOGIN_RETRY_MAX` |
| 2 | password accepted, second factor wanted | no | fixed `IBCP_2FA_RETRY_INTERVAL`, since retrying cannot supply a factor |
| 3 | could not tell (transport, parsing) | no | `min(IBCP_LOGIN_POLL_INTERVAL * attempts, IBCP_LOGIN_RETRY_INTERVAL)` |

```bash
G_LOGIN_REFUSALS=0
G_LOGIN_COOLDOWN_UNTIL=''
G_LOGIN_ATTEMPTS=0


function _ibcp_login_blocked {
    # True while a login attempt would be wasted or harmful. This gates logins
    # only: item 02's revival is credential-free and must never be gated.
    [ "$G_LOGIN_REFUSALS" -ge "$IBCP_LOGIN_MAX_ATTEMPTS" ] && return 0
    [ -n "$G_LOGIN_COOLDOWN_UNTIL" ] && \
        [ "$(date +%s)" -lt "$G_LOGIN_COOLDOWN_UNTIL" ]
}


function _ibcp_note_refusal {
    G_LOGIN_REFUSALS=$((G_LOGIN_REFUSALS + 1))
    if [ "$G_LOGIN_REFUSALS" -ge "$IBCP_LOGIN_MAX_ATTEMPTS" ]; then
        _err "• $G_LOGIN_REFUSALS refusals for $IB_USERNAME, so automated login stops.\n"
        _err "  log in through a browser at $IBCP_URL to reset IB's counter, then restart this container.\n"
        return
    fi
    G_LOGIN_COOLDOWN_UNTIL=$(( $(date +%s) + G_LOGIN_COOLDOWN ))
    _err "• not retrying login for $G_LOGIN_COOLDOWN s (attempt $G_LOGIN_REFUSALS of $IBCP_LOGIN_MAX_ATTEMPTS) to avoid locking the account.\n"
}
```

`G_LOGIN_COOLDOWN` doubles per refusal: start at `IBCP_LOGIN_RETRY_INTERVAL`
(900s today), double, cap at `IBCP_LOGIN_RETRY_MAX` (7200s). That is the shape of
IBeam's "presubmit buffer" growth
(`tmp/ibeam/ibeam/src/handlers/login_handler.py:344-352`) applied to whole login
attempts rather than to the click on a submit button, and it keeps the
retry-forever property of our design while removing the hammering risk.

`G_LOGIN_FAILED` stays, but becomes derived rather than authoritative: it means
"`_ibcp_login_blocked` is true", so existing readers keep working and AGENTS.md's
"stays set across a gateway restart on purpose" still holds, because the counters
live in the supervising shell, not in the gateway.

Two rules that fall out of item 03 and are worth restating here:

- Never attempt a login while the probe says `NOT_ANSWERING`. A gateway that is
  not answering cannot authenticate, and the failure lands in exit 3, which
  inflates `G_LOGIN_ATTEMPTS` for nothing.
- Once the cap is reached, say it once, then go quiet. The revival path keeps
  running every cycle, so a container whose password was mistyped once still
  recovers sessions it already holds.

## The part no in-process counter can fix

`IBCP_LOGIN_MAX_ATTEMPTS` is per container lifetime. A supervisor that restarts
the container on exit resets it to zero, which is exactly the failure IBeam
documents by setting `restart: 'no'` with the comment "Prevents
IBEAM_MAX_FAILED_AUTH from being exceeded"
(`tmp/ibeam/compose.yaml:9`, `tmp/ibeam/README.md:96`). Two options:

1. Document it, and recommend `restart: 'no'` or `on-failure` with a cap in the
   compose file, so the operator owns the decision.
2. Persist the refusal count to a file under `$IBCP_DIR` so it survives a
   restart, which turns one bad password guess into a cooldown that a restart
   cannot escape.

Recommend 1. Option 2 hides a real failure behind a file, and a restart after a
lockout is legitimate: IB's own counter needs a manual login to reset, which
AGENTS.md already says, and a human restarting the container is that human. Item
11 carries the compose line and the sentence.

## New knobs

`scripts/_env.sh`:

```bash
IBCP_LOGIN_MAX_ATTEMPTS="${IBCP_LOGIN_MAX_ATTEMPTS:-5}"
IBCP_LOGIN_RETRY_MAX="${IBCP_LOGIN_RETRY_MAX:-7200}"
IBCP_2FA_RETRY_INTERVAL="${IBCP_2FA_RETRY_INTERVAL:-3600}"
```

5 matches IBeam's `IBEAM_MAX_FAILED_AUTH` default
(`tmp/ibeam/ibeam/src/var.py:143`). Setting `IBCP_LOGIN_MAX_ATTEMPTS=0` must mean
"never stop trying, keep the doubling cooldown", which is what today effectively
does; that is the escape hatch for an operator who wants retry-forever.

## Acceptance

Offline, item 07's `fake_login.sh` with `FAKE_LOGIN_RC` set per scenario:

| Scenario | Expected |
|---|---|
| rc 1 once, then a drop-off | one cooldown line, then revival still attempted on later cycles |
| rc 1 five times | cooldown 900, 1800, 3600, 7200, then the "automated login stops" line exactly once, and no further login attempts |
| rc 2 repeatedly | the second-factor message, waits `IBCP_2FA_RETRY_INTERVAL`, refusal count stays 0 |
| rc 3 with a gateway that answers slowly | no refusal count, wait grows to `IBCP_LOGIN_RETRY_INTERVAL` and stops there |
| rc 1, then rc 0 | count resets to 0, cooldown cleared |
| rc 1 five times, then a gateway restart | count still 5, and the log says browser login is needed |
| rc 1 five times, `IBCP_LOGIN_MAX_ATTEMPTS=0` | doubling cooldown forever, no stop line |

Live, one deliberate bad password against a paper account, then confirm in IB's
own UI that the account is not locked, and that a correct password set in the
environment plus a container restart logs in.

`bash -n` over `scripts/*.sh`.

## Invariants

`$IB_PASSWORD` stays only in `_login_ibcp`'s stdin pipe: no new read, no argv, no
URL, and the refusal path must never print the helper's output verbatim if it
could echo an input (it cannot today, but the `_info` loop over `$_out` at
scripts/_run_ibcp.sh:103-106 is the place to keep an eye on). The doubling uses
`_sleep`, which the cycle already does. `G_LOGIN_FAILED`'s cross-restart
stickiness is preserved. No cap may ever block item 02's revival.

## Rollback

Restore `G_LOGIN_FAILED=true` as the single flag at the two `_login_ibcp` sites
and delete the counters; the ladder keeps working, with today's
retry-never behavior.

## Open questions

- Does IB answer differently for "wrong password" and "you are locked out for
  now"? The helper distinguishes `reached_max_login_attempts`
  (java/src/ibcpa/IbcpLogin.java:166-169); if that deserves a longer cooldown or
  an immediate cap rather than one more count, it becomes its own exit code in
  the helper, not a body grep in bash.
- Should exit 2 count once and then stop logins entirely? A second factor is
  never going to arrive on its own, so an hour-long cooldown may just be noise.
  Default here keeps it retrying because IB's own behavior (factors can be
  pre-authorized, or an IB Key prompt may time out into a usable state) is not
  settled. Item 07 cannot answer this; a live paper account with 2FA can.
