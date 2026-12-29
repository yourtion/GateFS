#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
rc=0
for script in [0-9][0-9]-*.sh; do
  [[ "$script" == "run-all.sh" ]] && continue
  echo "=== $script ==="
  if bash "$script"; then echo "OK   $script"; else echo "FAIL $script"; rc=1; fi
done
exit $rc
