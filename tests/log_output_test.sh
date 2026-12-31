#!/usr/bin/env bash
# Checks that entrypoint.sh does not write any part of GITHUB_TOKEN to its output.
# Run: bash tests/log_output_test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT

# Offline curl stub: every GitHub API call answers 404, so the run stops after fetching the issue
cat > "${STUB_DIR}/curl" << 'STUB'
#!/usr/bin/env bash
printf '{"message":"Not Found"}\n404\n'
STUB
chmod +x "${STUB_DIR}/curl"

fake_token="ghp_TESTONLYabcdefghijklmnopqrstuvwxyz0123"
output=$(PATH="${STUB_DIR}:${PATH}" \
    GITHUB_TOKEN="$fake_token" \
    ANTHROPIC_API_KEY="test-key" \
    WORKDIR="${STUB_DIR}/work" \
    bash "${SCRIPT_DIR}/../entrypoint.sh" git@github.com:owner/repo.git 1 test-branch 2>&1)

failures=0
if ! echo "$output" | grep -q "Fetching issue #1"; then
    echo "FAIL - run did not reach fetch_issue"
    failures=$((failures + 1))
fi
# Any 6+ character slice of the token after its "ghp_" prefix counts as a leak
for ((i = 4; i + 6 <= ${#fake_token}; i++)); do
    if echo "$output" | grep -qF "${fake_token:i:6}"; then
        echo "FAIL - output contains part of GITHUB_TOKEN"
        failures=$((failures + 1))
        break
    fi
done

if [ "$failures" -gt 0 ]; then
    exit 1
fi
echo "ok   - GITHUB_TOKEN does not appear in output"
