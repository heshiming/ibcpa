HOME_DIR="/home/ibcp"
IBCP_DIR="${IBCP_DIR:-$HOME_DIR}"
IBCP_EXEC=bin/run.sh
IBCP_DOWNLOAD_URL="${IBCP_DOWNLOAD_URL:-https://download2.interactivebrokers.com/portal/clientportal.gw.zip}"
IBCP_ZIP_FN=clientportal.gw.zip
IBCP_CONF_NAME=ibcpa.conf.yaml
IBCP_CONF_PATH="${IBCP_CONF_PATH:-/tmp/$IBCP_CONF_NAME}"
IBCP_LISTEN_PORT="${IBCP_LISTEN_PORT:-5001}"
IBCP_URL="${IBCP_URL:-http://localhost:$IBCP_LISTEN_PORT}"
# The gateway only serves localhost, so a published container port is reached
# through socat, which forwards to it and leaves it facing a localhost client.
# Set to off (or to the listen port) to run without the proxy.
IBCP_PORT="${IBCP_PORT:-5000}"
SOCAT_PIDFILE=/var/run/socat.pid
# Proxy restarts the cycle is allowed to attempt before it reports the published
# port unavailable and stops trying, so a port taken by something else produces a
# few error lines rather than a start-stop-daemon hammer every interval. 0 keeps
# trying forever.
IBCP_PROXY_LIMIT="${IBCP_PROXY_LIMIT:-3}"
IBCP_COOKIE_JAR="${IBCP_COOKIE_JAR:-/tmp/ibcpa.cookies.txt}"
IBCP_LOGIN_POLL_INTERVAL="${IBCP_LOGIN_POLL_INTERVAL:-5}"
IBCP_SESSION_POLL_INTERVAL="${IBCP_SESSION_POLL_INTERVAL:-60}"
# How much lifetime a ready session must still have before the cycle revives it
# ahead of expiry. The margin has to sit inside the countdown it anticipates: a
# live gateway runs the SSO lifetime down in about ten minutes, so fifteen minutes
# made every ready cycle due, which is a revival spent every poll and a log full
# of a call that changed nothing. Two polls at the interval above is the last
# moment that still leaves a cycle to spare. A revival measured not to have
# extended the session is not asked again either way; see _ibcp_refresh_session.
# Set to 0 to leave the ladder to discover the drop, which is what it is for.
IBCP_SESSION_REFRESH_AHEAD="${IBCP_SESSION_REFRESH_AHEAD:-120}"
# How often a ready session's countdown is repeated in the log when nothing about it
# changed. A countdown is a state, so the log carries its edges and one pulse: see
# _ibcp_report_deadline. 0 drops the pulse and leaves the edges alone. The number is
# deliberately nothing like IBCP_SESSION_POLL_INTERVAL: a live gateway re-anchors its
# window about every ten minutes, so repeating the read every poll spent sixty lines
# an hour saying the same thing, and the live value belongs in the state file.
IBCP_SESSION_LOG_INTERVAL="${IBCP_SESSION_LOG_INTERVAL:-3600}"
IBCP_LOGIN_RETRY_INTERVAL="${IBCP_LOGIN_RETRY_INTERVAL:-900}"
# A refusal doubles the wait above, up to here, so the pacing grows without a
# container ever going silent for good.
IBCP_LOGIN_RETRY_MAX="${IBCP_LOGIN_RETRY_MAX:-7200}"
# Refusals one container lifetime tolerates before it stops spending passwords and
# leaves the account to a human with a browser. 0 means never stop, which is what
# this did before there was a cap: the doubling cooldown alone keeps the pacing.
IBCP_LOGIN_MAX_ATTEMPTS="${IBCP_LOGIN_MAX_ATTEMPTS:-5}"
# A second factor is wanted, and retrying cannot supply one, so this is a fixed
# wait rather than a doubling one. It is not a refusal: IB accepted the password.
IBCP_2FA_RETRY_INTERVAL="${IBCP_2FA_RETRY_INTERVAL:-3600}"
IBCP_CURL_TIMEOUT="${IBCP_CURL_TIMEOUT:-30}"
# A status probe that gets nothing back is tried again a second later before the
# cycle reports the gateway as not answering, so the worst case is two
# IBCP_CURL_TIMEOUT windows, well inside IBCP_SESSION_POLL_INTERVAL.
IBCP_STATUS_RETRIES="${IBCP_STATUS_RETRIES:-2}"
# A revival is accepted before IB has actually put the session back, so the
# probe that decides whether it worked has to wait first.
IBCP_REAUTH_WAIT="${IBCP_REAUTH_WAIT:-15}"
# A competing session is cleared by logging out the client that holds it, which
# disconnects whoever that is: another gateway, another terminal, or an operator's
# own session on the same account. Set to off to leave the state alone, in which
# case only a browser login can clear it and the cycle says so and backs off.
IBCP_LOGOUT_ON_COMPETING="${IBCP_LOGOUT_ON_COMPETING:-true}"
# As with a revival: the logout is answered before the competing hold is gone, so
# the probe that decides whether clearing worked has to wait first.
IBCP_COMPETING_WAIT="${IBCP_COMPETING_WAIT:-5}"
# Failed recovery cycles one gateway gets before it is recycled. A cycle costs one
# revival, so this bounds how long a session stays broken, not how many passwords
# get spent.
IBCP_RECOVERY_LIMIT="${IBCP_RECOVERY_LIMIT:-3}"
# Consecutive cycles that got no answer at all before the gateway is recycled.
# Counted in cycles rather than seconds, so the bound is the same whether the loop
# is polling at the login interval or the session interval, and no second knob can
# disagree about which one applies.
IBCP_UNRESPONSIVE_LIMIT="${IBCP_UNRESPONSIVE_LIMIT:-3}"
# Every message from _info/_succeeded/_err carries the time it was written. The
# gateway writes to the same stream without one and docker only stamps lines it is
# asked to, so an unstamped line cannot be placed next to a stamped one. Set to
# off to drop the stamp, which is what every log in this repo looked like before
# there was one.
IBCP_LOG_TIMESTAMPS="${IBCP_LOG_TIMESTAMPS:-true}"
# What the last cycle knew, published for scripts/health.sh and for anyone who
# wants the answer without reading logs. Not inside $IBCP_DIR: that tree belongs
# to the gateway. The two defaults are repeated in health.sh, which sources
# nothing, so changing one means changing the other.
IBCP_HEALTH_FILE="${IBCP_HEALTH_FILE:-/tmp/ibcpa.state}"
IBCP_HEALTH_MAX_AGE="${IBCP_HEALTH_MAX_AGE:-180}"
# IB logs a gateway in with an SRP handshake, which is big integer and RSA
# arithmetic rather than bash, so it lives in java/ibcp-login.jar (java/build.sh
# builds it) and runs on the same JRE the gateway already needs.
IBCP_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IBCP_LOGIN_JAR="${IBCP_LOGIN_JAR:-$IBCP_SCRIPT_DIR/../java/ibcp-login.jar}"
IBCP_JAVA_BIN="${IBCP_JAVA_BIN:-java}"
IBCP_JAVA_OPTS="${IBCP_JAVA_OPTS:--Xmx64m}"
