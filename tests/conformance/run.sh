#!/bin/sh
set -eu

runner=$1
output=$(mktemp -d "${TMPDIR:-/tmp}/mcp-client-conformance.XXXXXX")
status=0
while read -r revision scenario; do
  printf '\n%s %s\n' "$revision" "$scenario"
  "$runner" client \
    --command 'nvim --headless --noplugin -u NONE -l tests/conformance/client.lua' \
    --spec-version "$revision" \
    --scenario "$scenario" \
    --timeout 10000 \
    --output-dir "$output/$revision-$scenario" || status=1
done <<'EOF'
2025-11-25 initialize
2025-11-25 tools_call
2025-11-25 sse-retry
2026-07-28 tools_call
2026-07-28 request-metadata
2026-07-28 http-standard-headers
2026-07-28 http-custom-headers
EOF
printf '\nConformance reports: %s\n' "$output"
exit "$status"
