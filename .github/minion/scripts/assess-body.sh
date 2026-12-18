#!/usr/bin/env bash
# Usage: assess-body.sh <assessment.md> <body.md>   (env: ASSESS_RESULT AGENT HEAD_SHA)
set -euo pipefail

in=${1:?usage: assess-body.sh <assessment.md> <body.md>}
out=${2:?usage: assess-body.sh <assessment.md> <body.md>}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

hint=''
if [[ $ASSESS_RESULT != success ]] || ! "$here/sanitize.sh" "$in" "$out"; then
  echo "The assessment run produced no result." > "$out"
elif [[ $AGENT == reader ]]; then
  hint=" Comment \`/minion review\` for a second look by the bigger model."
fi
model=$(jq -r --arg a "$AGENT" '.agent[$a].model' "$here/../opencode.json")
printf '%s\n\n<sub>Advisory only. Model: %s. Commit: %s. [Run](%s)%s</sub>\n' \
  "$("$here/cut-to.sh" 60000 < "$out")" "$model" "${HEAD_SHA:0:7}" "$RUN_URL" "$hint" > "$out.tmp"
mv "$out.tmp" "$out"
