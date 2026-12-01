#!/usr/bin/env bash
# Install gitleaks (once) and scan the lab tree for leaked credentials.
source "$(dirname "$0")/lib.sh"
GL=~/.local/bin/gitleaks
if [ ! -x "$GL" ]; then
  log "installing gitleaks to ~/.local/bin ..."
  mkdir -p ~/.local/bin
  curl -sSL https://github.com/gitleaks/gitleaks/releases/download/v8.21.2/gitleaks_8.21.2_linux_x64.tar.gz \
    | tar -xz -C ~/.local/bin gitleaks
fi
TARGETS=("$@")
[ ${#TARGETS[@]} -eq 0 ] && TARGETS=("$LAB" "$(dirname "$LAB")/evidence")
for t in "${TARGETS[@]}"; do
  echo "=== scan $t"
  "$GL" detect --no-git --source "$t" --redact --exit-code 0 -f json 2>/dev/null \
    | jq -r '. | "\(.Path):\(.Line) \(.RuleID)"' | sort | uniq -c | sort -rn | head -20
done
