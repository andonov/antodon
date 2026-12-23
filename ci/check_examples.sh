#!/usr/bin/env bash
# ci/check_examples.sh — every example still parses: its shell scripts
# (bash -n), its Python (compiled), its JSON (profiles, scenarios) and its
# compose files (docker compose config, when Docker is there). Runs no model
# and downloads nothing; the examples' own READMEs show their full runs.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
fail=0
ok()  { echo "ok   $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }
while IFS= read -r f; do
    case "$f" in
        *.sh)   bash -n "$f" 2>/tmp/ce.$$ && ok "$f" || bad "$f" "$(head -1 /tmp/ce.$$)" ;;
        *.py)   python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read(), sys.argv[1])' "$f" 2>/tmp/ce.$$ \
                    && ok "$f" || bad "$f" "$(tail -1 /tmp/ce.$$)" ;;
        *.json) python3 -m json.tool "$f" >/dev/null 2>/tmp/ce.$$ && ok "$f" || bad "$f" "$(tail -1 /tmp/ce.$$)" ;;
        *.yml)  if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
                    echo "skip $f (no docker compose)"; continue; fi
                # an example's compose file is an overlay on the quickstart's, used as its
                # script uses it (from its folder, quickstart first); a stand-in token
                case "$f" in
                    examples/*/compose.yml) [[ "$f" == examples/quickstart/compose.yml ]] && files=(-f compose.yml) \
                                                || files=(-f ../quickstart/compose.yml -f compose.yml) ;;
                    *) files=(-f "$(basename "$f")") ;;
                esac
                (cd "$(dirname "$f")" && EAGENT_API_TOKEN=check-token-0123456789abcdef docker compose "${files[@]}" config -q) \
                    2>/tmp/ce.$$ && ok "$f" || bad "$f" "$(tail -1 /tmp/ce.$$)" ;;
    esac
done < <(find examples docs/examples compose.yml -type f \( -name '*.sh' -o -name '*.py' -o -name '*.json' \
             -o -name 'compose*.yml' -o -name 'docker-compose*.yml' \) -not -path '*/work/*' | sort)
rm -f /tmp/ce.$$
[[ $fail == 0 ]] && echo "examples: ok" || { echo "examples: FAILED"; exit 1; }
