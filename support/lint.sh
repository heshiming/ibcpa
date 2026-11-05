#!/bin/bash
# The only static check this repo has: every shell file has to parse.
set -u

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
status=0

for file in "$REPO_DIR"/scripts/*.sh "$REPO_DIR"/support/*.sh; do
    if ! bash -n "$file"; then
        echo "FAIL $file"
        status=1
    fi
done

if [ "$status" = 0 ]; then
    echo 'PASS lint'
fi
exit "$status"
