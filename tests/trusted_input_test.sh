#!/usr/bin/env bash
# Tests for the trusted-author checks in entrypoint.sh.
# Run: bash tests/trusted_input_test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Dummy values: sourcing only defines functions, nothing is called over the network
export GITHUB_TOKEN="test-token"
export ANTHROPIC_API_KEY="test-key"
unset TRUSTED_AUTHOR_ASSOCIATIONS

# shellcheck source=../entrypoint.sh
source "${SCRIPT_DIR}/../entrypoint.sh" git@github.com:owner/repo.git 1 test-branch
set +e

failures=0
assert_eq() {
    local expected="$1" actual="$2" name="$3"
    if [ "$expected" = "$actual" ]; then
        echo "ok   - ${name}"
    else
        echo "FAIL - ${name}: expected '${expected}', got '${actual}'"
        failures=$((failures + 1))
    fi
}

comments='[
  {"user":{"login":"maintainer"},"author_association":"MEMBER","body":"keep 1"},
  {"user":{"login":"outsider"},"author_association":"NONE","body":"drop 1"},
  {"user":{"login":"collab"},"author_association":"COLLABORATOR","body":"keep 2"},
  {"user":{"login":"contrib"},"author_association":"CONTRIBUTOR","body":"drop 2"},
  {"user":{"login":"owner"},"author_association":"OWNER","body":"keep 3"},
  {"user":{"login":"noassoc"},"body":"drop 3"}
]'

assert_eq "keep 1,keep 2,keep 3" \
    "$(echo "$comments" | filter_trusted_comments | jq -r '[.[].body] | join(",")')" \
    "default allowlist keeps only OWNER/MEMBER/COLLABORATOR comments"

assert_eq "[]" "$(echo '{"message":"Not Found"}' | filter_trusted_comments | jq -c '.')" \
    "non-array API response yields no comments"

assert_eq "[]" "$(echo '[]' | filter_trusted_comments | jq -c '.')" \
    "empty comment list stays empty"

for a in OWNER MEMBER COLLABORATOR; do
    is_trusted_association "$a"; assert_eq 0 "$?" "${a} issue author is trusted"
done
for a in NONE CONTRIBUTOR FIRST_TIME_CONTRIBUTOR FIRST_TIMER MANNEQUIN "" "MEMBER OWNER"; do
    is_trusted_association "$a"; assert_eq 1 "$?" "'${a}' issue author is not trusted"
done

TRUSTED_AUTHOR_ASSOCIATIONS="OWNER MEMBER COLLABORATOR CONTRIBUTOR"
assert_eq "keep 1,keep 2,drop 2,keep 3" \
    "$(echo "$comments" | filter_trusted_comments | jq -r '[.[].body] | join(",")')" \
    "allowlist can be widened per job"
is_trusted_association CONTRIBUTOR; assert_eq 0 "$?" "widened allowlist trusts CONTRIBUTOR"

if [ "$failures" -gt 0 ]; then
    echo "${failures} test(s) failed"
    exit 1
fi
echo "all tests passed"
