#!/bin/bash
# Stands in for "$IBCP_JAVA_BIN" $IBCP_JAVA_OPTS -jar "$IBCP_LOGIN_JAR" ... so
# _login_ibcp's exit-code handling is testable: 0 accepted, 1 refused, 2 second
# factor, 3 could not tell. Dev only, never in the image.
#
# The two stdin lines are the credentials. Read them, insist both are there, and
# never echo either one: the argv echo below is what proves the password never
# reached the command line.
set -u

user=''
password=''
IFS= read -r user
IFS= read -r password

if [ -z "$user" ] || [ -z "$password" ]; then
    echo 'fake login helper: expected a username and a password on stdin' >&2
    exit 3
fi

echo "fake login helper: got two stdin lines for $user"
echo "fake login helper: argv: $*"

# A wedged helper, for the case where the login never comes back.
if [ -n "${FAKE_LOGIN_HANG:-}" ]; then
    sleep "$FAKE_LOGIN_HANG"
fi

rc="${FAKE_LOGIN_RC:-0}"
if [ "$rc" = 0 ]; then
    # The handshake worked, so the session is there for the next probe to find.
    curl -s --max-time 5 -X POST -H 'Content-Length: 0' \
        "http://127.0.0.1:${FAKE_PORT:?}/__ctl/scenario?name=${FAKE_LOGIN_SCENARIO:-logged-in}" \
        >/dev/null
    echo 'fake login helper: login accepted'
fi

sleep 1
exit "$rc"
