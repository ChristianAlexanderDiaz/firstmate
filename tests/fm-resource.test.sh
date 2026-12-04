#!/usr/bin/env bash
# Real Unix-socket/process tests; policy time is advanced in the fixture owner.
set -eu
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
export PYTHONDONTWRITEBYTECODE=1
# shellcheck source=tests/resource-helpers.sh
. "$ROOT/tests/resource-helpers.sh"
exec python3 "$ROOT/tests/fm-resource.test.py" "$@"
