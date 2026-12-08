#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
set -a; . "$here/.env"; set +a
for inst in $INSTANCES; do podman rm -f "fakefish-${inst%%[:=]*}" 2>/dev/null || true; done
