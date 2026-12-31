#!/usr/bin/env bash
set -euo pipefail

#
# ralph.sh - Autonomous Claude Code runner for GitHub issues
#
# Usage: ./ralph.sh <repo_url> <issue_id> <branch_name>
#
# Environment variables:
#   GITHUB_TOKEN      - GitHub token for API access (required)
#   ANTHROPIC_API_KEY - Anthropic API key for Claude (required)
#   MAX_ITERATIONS    - Max loop iterations (default: 10)
#   ITERATION_DELAY   - Delay between iterations in seconds (default: 5)
#   WORKDIR           - Working directory (default: /tmp/ralph-workspace)
#   TRUSTED_AUTHOR_ASSOCIATIONS - Space-separated GitHub author associations whose
#                       issue text is passed to Claude (default: "OWNER MEMBER COLLABORATOR")
#

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

log_info() { echo -e "${BLUE}[INFO]${NC} $1" >&2; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1" >&2; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1" >&2; }
log_error() { echo -e "${RED}[ERROR]${NC} $1" >&2; }

# Defaults
MAX_ITERATIONS="${MAX_ITERATIONS:-10}"
ITERATION_DELAY="${ITERATION_DELAY:-5}"
WORKDIR="${WORKDIR:-/tmp/ralph-workspace}"
COMPLETION_MARKER=":::TASK_COMPLETE:::"
TRUSTED_AUTHOR_ASSOCIATIONS="${TRUSTED_AUTHOR_ASSOCIATIONS:-OWNER MEMBER COLLABORATOR}"

# Fork tracking variables (set during execution)
USING_FORK=false
FORK_OWNER=""
FORK_URL=""
UPSTREAM_OWNER_REPO=""
PR_URL=""

# Cost tracking
TOTAL_INPUT_TOKENS=0
TOTAL_OUTPUT_TOKENS=0
DIRECT_COST=0

# Validate arguments
if [ $# -lt 3 ] || [ $# -gt 4 ]; then
    echo "Usage: $0 <repo_url> <issue_id> <branch_name> [issue_source]"
    echo ""
    echo "Arguments:"
    echo "  repo_url     - GitHub repo URL where code changes go (e.g., git@github.com:owner/repo.git)"
    echo "  issue_id     - GitHub issue number (e.g., 42)"
    echo "  branch_name  - Branch to create/checkout for commits"
    echo "  issue_source - (Optional) owner/repo where issue lives (for cross-repo issues)"
    echo ""
    echo "Environment variables:"
    echo "  GITHUB_TOKEN      - GitHub token for API access (required)"
    echo "  ANTHROPIC_API_KEY - Anthropic API key for Claude (required)"
    echo "  MAX_ITERATIONS    - Max loop iterations (default: 10)"
    echo "  ITERATION_DELAY   - Delay between iterations in seconds (default: 5)"
    exit 1
fi

REPO_URL="$1"
ISSUE_ID="$2"
BRANCH_NAME="$3"
ISSUE_SOURCE="${4:-}"  # Optional: owner/repo for cross-repo issues

# Validate environment
if [ -z "${GITHUB_TOKEN:-}" ]; then
    log_error "GITHUB_TOKEN environment variable is required"
    exit 1
fi

if [ -z "${ANTHROPIC_API_KEY:-}" ]; then
    log_error "ANTHROPIC_API_KEY environment variable is required"
    exit 1
fi

# Extract owner and repo from URL
# Supports: git@github.com:owner/repo.git or https://github.com/owner/repo.git
extract_owner_repo() {
    local url="$1"
    local owner_repo
    
    if [[ "$url" =~ git@github\.com:(.+)/(.+)\.git ]]; then
        echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
    elif [[ "$url" =~ git@github\.com:(.+)/(.+) ]]; then
        echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
    elif [[ "$url" =~ https://github\.com/(.+)/(.+)\.git ]]; then
        echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
    elif [[ "$url" =~ https://github\.com/(.+)/(.+) ]]; then
        echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
    else
        log_error "Could not parse owner/repo from URL: $url"
        exit 1
    fi
}

# Fetch GitHub issue details
fetch_issue() {
    local owner_repo="$1"
    local issue_id="$2"
    
    log_info "Fetching issue #${issue_id} from ${owner_repo}..."
    log_info "Using token: ${GITHUB_TOKEN:0:10}..."
    
    local issue_response http_code
    issue_response=$(curl -s -w "\n%{http_code}" -H "Authorization: token ${GITHUB_TOKEN}" \
        -H "Accept: application/vnd.github.v3+json" \
        "https://api.github.com/repos/${owner_repo}/issues/${issue_id}")
    
    log_info "Raw response length: ${#issue_response}"
    
    http_code=$(echo "$issue_response" | tail -n1)
    issue_response=$(echo "$issue_response" | sed '$d')
    
    # Check HTTP status
    if [ "$http_code" != "200" ]; then
        log_error "GitHub API returned HTTP $http_code"
        log_error "Response: $issue_response"
        exit 1
    fi
    
    # Validate JSON
    if ! echo "$issue_response" | jq -e '.' > /dev/null 2>&1; then
        log_error "Invalid JSON response from GitHub API"
        log_error "Response: $issue_response"
        exit 1
    fi
    
    # Check for API errors
    if echo "$issue_response" | jq -e '.message' > /dev/null 2>&1; then
        local error_msg
        error_msg=$(echo "$issue_response" | jq -r '.message')
        log_error "GitHub API error: $error_msg"
        exit 1
    fi
    
    echo "$issue_response"
}

# Fetch issue comments
fetch_comments() {
    local owner_repo="$1"
    local issue_id="$2"
    
    log_info "Fetching comments for issue #${issue_id}..."
    
    curl -s -H "Authorization: token ${GITHUB_TOKEN}" \
        -H "Accept: application/vnd.github.v3+json" \
        "https://api.github.com/repos/${owner_repo}/issues/${issue_id}/comments"
}

# Check whether a GitHub author_association is in TRUSTED_AUTHOR_ASSOCIATIONS
is_trusted_association() {
    local association="$1"
    local trusted

    [ -n "$association" ] || return 1
    for trusted in $TRUSTED_AUTHOR_ASSOCIATIONS; do
        if [ "$association" = "$trusted" ]; then
            return 0
        fi
    done
    return 1
}

# Keep only comments written by trusted authors (reads a JSON array on stdin)
filter_trusted_comments() {
    jq --arg trusted "$TRUSTED_AUTHOR_ASSOCIATIONS" '
        ($trusted | split(" ") | map(select(length > 0))) as $allowed
        | if type == "array"
          then [ .[] | select((.author_association // "") as $a | $allowed | index($a) != null) ]
          else []
          end'
}

# Generate prompt from issue context
generate_prompt() {
    local issue_json="$1"
    local comments_json="$2"
    local issue_id="$3"
    local issue_source="${4:-}"  # Optional: owner/repo for cross-repo
    
    local title body labels
    title=$(echo "$issue_json" | jq -r '.title')
    body=$(echo "$issue_json" | jq -r '.body // "No description provided"')
    labels=$(echo "$issue_json" | jq -r '[.labels[].name] | join(", ") // "none"')
    
    # Build issue reference
    local issue_ref
    if [ -n "$issue_source" ]; then
        issue_ref="https://github.com/${issue_source}/issues/${issue_id}"
    else
        issue_ref="#${issue_id}"
    fi
    
    # Format comments
    local comments_formatted=""
    local comment_count
    comment_count=$(echo "$comments_json" | jq 'length')
    
    if [ "$comment_count" -gt 0 ]; then
        comments_formatted=$(echo "$comments_json" | jq -r '.[] | "### Comment by @\(.user.login):\n\(.body)\n"')
    fi
    
    cat << EOF
# Task: GitHub Issue ${issue_ref}

## Title
${title}

## Labels
${labels}

## Description
${body}

## Discussion
${comments_formatted:-"No comments on this issue."}

---

## Instructions

You are an autonomous coding agent. Your task is to implement a solution for the GitHub issue described above.

**Important guidelines:**
1. Read and understand the issue thoroughly before making changes
2. Follow the existing code style and conventions in the repository
3. Make focused, minimal changes that address the issue
4. Add or update tests if applicable
5. Ensure your changes don't break existing functionality

**When you have completed the task:**
- Make sure all changes are saved
- Output the following marker on its own line: ${COMPLETION_MARKER}

**If you cannot complete the task:**
- Explain what's blocking you
- Still output the completion marker so the loop can exit

Begin implementing the solution now.
EOF
}

# Setup SSH for GitHub
setup_ssh() {
    log_info "Setting up SSH configuration..."
    
    mkdir -p ~/.ssh
    chmod 700 ~/.ssh
    
    # Add GitHub to known hosts if not present
    if ! grep -q "github.com" ~/.ssh/known_hosts 2>/dev/null; then
        ssh-keyscan -t ed25519 github.com >> ~/.ssh/known_hosts 2>/dev/null || true
        ssh-keyscan -t rsa github.com >> ~/.ssh/known_hosts 2>/dev/null || true
    fi
}

# Setup GitHub CLI authentication
setup_gh_cli() {
    log_info "Setting up GitHub CLI authentication..."
    
    # gh CLI uses GITHUB_TOKEN env var automatically, but we can also set it explicitly
    echo "${GITHUB_TOKEN}" | gh auth login --with-token 2>/dev/null || {
        log_warn "gh auth login returned non-zero, but may still work with GITHUB_TOKEN"
    }
    
    # Verify authentication
    if gh auth status &>/dev/null; then
        log_success "GitHub CLI authenticated successfully"
    else
        log_warn "GitHub CLI authentication status unclear, proceeding anyway"
    fi
}

# Check if user has write access to repository
check_write_access() {
    local owner_repo="$1"
    
    log_info "Checking write access to ${owner_repo}..."
    
    # Use GitHub API to check permissions
    local response
    response=$(curl -s -H "Authorization: token ${GITHUB_TOKEN}" \
        -H "Accept: application/vnd.github.v3+json" \
        "https://api.github.com/repos/${owner_repo}")
    
    # Check if we have push permission
    local can_push
    can_push=$(echo "$response" | jq -r '.permissions.push // false')
    
    if [ "$can_push" = "true" ]; then
        log_success "Write access confirmed for ${owner_repo}"
        return 0
    else
        log_info "No write access to ${owner_repo}"
        return 1
    fi
}

# Get authenticated user's login
get_current_user() {
    local response
    response=$(curl -s -H "Authorization: token ${GITHUB_TOKEN}" \
        -H "Accept: application/vnd.github.v3+json" \
        "https://api.github.com/user")
    
    echo "$response" | jq -r '.login'
}

# Fork repository if needed
fork_repo_if_needed() {
    local owner_repo="$1"
    
    # First, check if we have write access
    if check_write_access "$owner_repo"; then
        USING_FORK=false
        log_info "Using direct push (write access confirmed)"
        return 0
    fi
    
    log_info "No write access, attempting to fork repository..."
    
    # Get current user
    FORK_OWNER=$(get_current_user)
    if [ -z "$FORK_OWNER" ] || [ "$FORK_OWNER" = "null" ]; then
        log_error "Could not determine authenticated user"
        exit 1
    fi
    log_info "Authenticated as: ${FORK_OWNER}"
    
    # Extract repo name from owner/repo
    local repo_name
    repo_name=$(echo "$owner_repo" | cut -d'/' -f2)
    
    # Check if fork already exists
    local fork_check
    fork_check=$(curl -s -H "Authorization: token ${GITHUB_TOKEN}" \
        -H "Accept: application/vnd.github.v3+json" \
        "https://api.github.com/repos/${FORK_OWNER}/${repo_name}")
    
    local fork_exists
    fork_exists=$(echo "$fork_check" | jq -r '.fork // false')
    
    if [ "$fork_exists" = "true" ]; then
        log_info "Fork already exists at ${FORK_OWNER}/${repo_name}"
    else
        log_info "Creating fork of ${owner_repo}..."
        
        # Create fork using gh CLI
        if ! gh repo fork "$owner_repo" --clone=false; then
            log_error "Failed to create fork"
            exit 1
        fi
        
        log_success "Fork created successfully"
        
        # Wait for fork to be ready
        log_info "Waiting for fork to be ready..."
        sleep 5
    fi
    
    USING_FORK=true
    FORK_URL="git@github.com:${FORK_OWNER}/${repo_name}.git"
    UPSTREAM_OWNER_REPO="$owner_repo"
    
    log_success "Will use fork: ${FORK_URL}"
}

# Clone repository
clone_repo() {
    local repo_url="$1"
    local workdir="$2"
    
    log_info "Cloning repository..."
    
    rm -rf "$workdir"
    mkdir -p "$workdir"
    
    git clone "$repo_url" "$workdir/repo"
    cd "$workdir/repo"
}

# Setup branch
setup_branch() {
    local branch_name="$1"
    
    log_info "Setting up branch: ${branch_name}"
    
    # Configure git
    git config user.name "Ralph Bot"
    git config user.email "ralph-bot@automated.local"
    
    # Try to checkout existing branch or create new one
    if git rev-parse --verify "origin/${branch_name}" > /dev/null 2>&1; then
        log_info "Checking out existing remote branch..."
        git checkout -b "$branch_name" "origin/${branch_name}"
    elif git rev-parse --verify "$branch_name" > /dev/null 2>&1; then
        log_info "Checking out existing local branch..."
        git checkout "$branch_name"
    else
        log_info "Creating new branch from default branch..."
        git checkout -b "$branch_name"
    fi
}

# Run Claude Code
run_claude() {
    local prompt_file="$1"
    local output_file="$2"
    
    log_info "Running Claude Code..."
    
    # Run Claude with the prompt, streaming output to terminal and file
    # Using --print for non-interactive mode and --dangerously-skip-permissions for automation
    # Using --verbose to get token usage stats at the end
    claude --print \
           --verbose \
           --dangerously-skip-permissions \
           "$(cat "$prompt_file")" 2>&1 | tee "$output_file"
    
    return ${PIPESTATUS[0]}
}

# Check if task is complete
is_task_complete() {
    local output_file="$1"
    
    if grep -q "$COMPLETION_MARKER" "$output_file"; then
        return 0
    fi
    return 1
}

# Commit and push changes
commit_and_push() {
    local issue_id="$1"
    local branch_name="$2"
    local issue_source="${3:-}"  # Optional: owner/repo for cross-repo
    
    log_info "Checking for changes to commit..."
    
    # Add all changes
    git add -A
    
    # Check if there are changes to commit
    if git diff --staged --quiet; then
        log_warn "No changes to commit"
        return 0
    fi
    
    log_info "Committing changes..."
    
    # Build commit message - use full URL for cross-repo issues
    local issue_ref
    if [ -n "$issue_source" ]; then
        issue_ref="https://github.com/${issue_source}/issues/${issue_id}"
    else
        issue_ref="#${issue_id}"
    fi
    
    git commit -m "Fixes ${issue_ref}

Automated implementation by Ralph Bot.
This commit addresses the requirements specified in ${issue_ref}."
    
    log_info "Pushing to origin/${branch_name}..."
    git push -u origin "$branch_name"
    
    log_success "Changes pushed successfully!"
}

# Create pull request
create_pull_request() {
    local issue_id="$1"
    local branch_name="$2"
    local issue_source="${3:-}"
    local target_owner_repo="$4"
    local issue_title="$5"
    
    log_info "Creating pull request..."
    
    # Build issue reference for PR
    local issue_ref
    if [ -n "$issue_source" ]; then
        issue_ref="https://github.com/${issue_source}/issues/${issue_id}"
    else
        issue_ref="#${issue_id}"
    fi
    
    # Get default branch of target repo
    local default_branch
    default_branch=$(curl -s -H "Authorization: token ${GITHUB_TOKEN}" \
        -H "Accept: application/vnd.github.v3+json" \
        "https://api.github.com/repos/${target_owner_repo}" | jq -r '.default_branch')
    
    if [ -z "$default_branch" ] || [ "$default_branch" = "null" ]; then
        default_branch="main"
    fi
    log_info "Target default branch: ${default_branch}"
    
    # Build PR title and body
    local pr_title="Fixes ${issue_ref}: ${issue_title}"
    local pr_body="## Summary

This pull request implements a solution for ${issue_ref}.

## Issue Reference
${issue_ref}

## Implementation
Automated implementation by Ralph Bot using Claude Code.

---
*This PR was created automatically by [Ralph](https://github.com/decocms/ralph).*"
    
    local pr_response
    
    if [ "$USING_FORK" = true ]; then
        log_info "Creating PR from fork ${FORK_OWNER}:${branch_name} to ${target_owner_repo}:${default_branch}"
        
        # Create PR from fork to upstream
        pr_response=$(gh pr create \
            --repo "$target_owner_repo" \
            --head "${FORK_OWNER}:${branch_name}" \
            --base "$default_branch" \
            --title "$pr_title" \
            --body "$pr_body" 2>&1) || {
            log_warn "gh pr create returned non-zero exit code"
            log_warn "Response: $pr_response"
        }
    else
        log_info "Creating PR from ${branch_name} to ${default_branch} in ${target_owner_repo}"
        
        # Create PR within same repo
        pr_response=$(gh pr create \
            --repo "$target_owner_repo" \
            --head "$branch_name" \
            --base "$default_branch" \
            --title "$pr_title" \
            --body "$pr_body" 2>&1) || {
            log_warn "gh pr create returned non-zero exit code"
            log_warn "Response: $pr_response"
        }
    fi
    
    # Extract PR URL from response
    if [[ "$pr_response" =~ (https://github\.com/[^[:space:]]+/pull/[0-9]+) ]]; then
        PR_URL="${BASH_REMATCH[1]}"
        log_success "Pull request created: ${PR_URL}"
    else
        log_warn "Could not extract PR URL from response: $pr_response"
        PR_URL="$pr_response"
    fi
}

# Parse Claude Code output for cost/token information
parse_claude_cost() {
    local output_file="$1"
    
    log_info "Parsing Claude cost information from verbose output..."
    
    local input_tokens=0
    local output_tokens=0
    local total_cost=""
    
    # Look for cost summary in verbose output
    # Claude --verbose typically outputs something like:
    # "Total cost: $0.55" or "Cost: $0.12"
    if grep -qiE "total.?cost|^cost:" "$output_file" 2>/dev/null; then
        local cost_line
        cost_line=$(grep -iE 'total.?cost|^cost:' "$output_file" | tail -1)
        if [ -n "$cost_line" ]; then
            total_cost=$(echo "$cost_line" | grep -oE '\$[0-9]+\.?[0-9]*' | tr -d '$' | head -1)
            log_info "Found cost in output: \$${total_cost}"
        fi
    fi
    
    # Look for token counts in verbose output
    # Patterns: "input_tokens: 1234" or "Input tokens: 1,234" or "1234 input tokens"
    if grep -qiE "input.?tokens" "$output_file" 2>/dev/null; then
        input_tokens=$(grep -oiE '(input.?tokens[:\s]*[0-9,]+|[0-9,]+\s*input.?tokens)' "$output_file" | grep -oE '[0-9,]+' | tr -d ',' | tail -1 || echo "0")
    fi
    
    if grep -qiE "output.?tokens" "$output_file" 2>/dev/null; then
        output_tokens=$(grep -oiE '(output.?tokens[:\s]*[0-9,]+|[0-9,]+\s*output.?tokens)' "$output_file" | grep -oE '[0-9,]+' | tr -d ',' | tail -1 || echo "0")
    fi
    
    # If we found cost but not tokens, estimate tokens from cost
    if [ -n "$total_cost" ] && [ "$input_tokens" = "0" ]; then
        # Rough estimate: average $9/million tokens → $0.01 = ~1111 tokens
        input_tokens=$(echo "scale=0; $total_cost * 111111" | bc 2>/dev/null || echo "0")
        log_info "Estimated tokens from cost: ${input_tokens}"
    fi
    
    # Clean up values
    input_tokens=$(echo "$input_tokens" | tr -cd '0-9' | head -c 15)
    output_tokens=$(echo "$output_tokens" | tr -cd '0-9' | head -c 15)
    input_tokens=${input_tokens:-0}
    output_tokens=${output_tokens:-0}
    
    # Accumulate totals
    TOTAL_INPUT_TOKENS=$((TOTAL_INPUT_TOKENS + input_tokens))
    TOTAL_OUTPUT_TOKENS=$((TOTAL_OUTPUT_TOKENS + output_tokens))
    
    log_info "This iteration - Input: ${input_tokens}, Output: ${output_tokens}"
    log_info "Running totals - Input: ${TOTAL_INPUT_TOKENS}, Output: ${TOTAL_OUTPUT_TOKENS}"
    
    # Store direct cost if found
    if [ -n "$total_cost" ]; then
        # Export for use in reporting (accumulate across iterations)
        DIRECT_COST=$(echo "scale=4; ${DIRECT_COST:-0} + $total_cost" | bc 2>/dev/null || echo "$total_cost")
        log_info "Direct cost from Claude: \$${total_cost} (total: \$${DIRECT_COST})"
    fi
}

# Calculate cost - use direct cost from Claude if available, otherwise estimate
calculate_cost() {
    # If we captured direct cost from Claude's output, use that
    if [ -n "$DIRECT_COST" ] && [ "$DIRECT_COST" != "0" ]; then
        echo "$DIRECT_COST"
        return
    fi
    
    # Fallback: Estimate from token counts
    # Anthropic Claude Sonnet 4 pricing:
    # Input: $3.00 per million tokens
    # Output: $15.00 per million tokens
    local input_cost_per_million=3.00
    local output_cost_per_million=15.00
    
    local input_cost
    local output_cost
    local total_cost
    
    input_cost=$(echo "scale=4; $TOTAL_INPUT_TOKENS * $input_cost_per_million / 1000000" | bc 2>/dev/null || echo "0")
    output_cost=$(echo "scale=4; $TOTAL_OUTPUT_TOKENS * $output_cost_per_million / 1000000" | bc 2>/dev/null || echo "0")
    total_cost=$(echo "scale=4; $input_cost + $output_cost" | bc 2>/dev/null || echo "0")
    
    echo "$total_cost"
}

# Format cost report for display
format_cost_report() {
    local total_cost
    total_cost=$(calculate_cost)
    
    local cost_source="estimated"
    if [ -n "$DIRECT_COST" ] && [ "$DIRECT_COST" != "0" ]; then
        cost_source="from Claude"
    fi
    
    cat << EOF

================================================================================
                           RALPH COST REPORT
================================================================================

Token Usage:
  - Input tokens:  ${TOTAL_INPUT_TOKENS}
  - Output tokens: ${TOTAL_OUTPUT_TOKENS}
  - Total tokens:  $((TOTAL_INPUT_TOKENS + TOTAL_OUTPUT_TOKENS))

Cost (${cost_source}):
  - TOTAL COST:    \$${total_cost}

================================================================================
EOF
}

# Post comment to GitHub issue
post_issue_comment() {
    local owner_repo="$1"
    local issue_id="$2"
    local pr_url="$3"
    local cost_info="$4"
    local success="${5:-true}"
    
    log_info "Posting comment to issue #${issue_id}..."
    
    local status_emoji status_text
    if [ "$success" = "true" ]; then
        status_emoji="white_check_mark"
        status_text="completed successfully"
    else
        status_emoji="warning"
        status_text="completed with warnings"
    fi
    
    local total_cost
    total_cost=$(calculate_cost)
    
    local cost_label="Cost"
    if [ -z "$DIRECT_COST" ] || [ "$DIRECT_COST" = "0" ]; then
        cost_label="Estimated Cost"
    fi
    
    local comment_body
    comment_body=$(cat << EOF
## :robot: Ralph Bot Report

**Status:** :${status_emoji}: Task ${status_text}

### Pull Request
${pr_url:-"No PR created"}

### Cost Summary
| Metric | Value |
|--------|-------|
| Input Tokens | ${TOTAL_INPUT_TOKENS} |
| Output Tokens | ${TOTAL_OUTPUT_TOKENS} |
| **${cost_label}** | **\$${total_cost}** |

---
*Automated by [Ralph](https://github.com/decocms/ralph) - Autonomous Claude Code Runner*
EOF
)
    
    # Escape the comment body for JSON
    local escaped_body
    escaped_body=$(echo "$comment_body" | jq -Rs '.')
    
    # Post comment using GitHub API
    local response
    response=$(curl -s -X POST \
        -H "Authorization: token ${GITHUB_TOKEN}" \
        -H "Accept: application/vnd.github.v3+json" \
        -d "{\"body\": ${escaped_body}}" \
        "https://api.github.com/repos/${owner_repo}/issues/${issue_id}/comments")
    
    # Check if comment was created
    local comment_url
    comment_url=$(echo "$response" | jq -r '.html_url // empty')
    
    if [ -n "$comment_url" ]; then
        log_success "Comment posted: ${comment_url}"
    else
        log_warn "Could not confirm comment was posted"
        log_warn "Response: $response"
    fi
}

# Main execution
main() {
    log_info "Starting Ralph - Autonomous Claude Code Runner"
    log_info "Target repository: ${REPO_URL}"
    log_info "Issue: #${ISSUE_ID}"
    log_info "Branch: ${BRANCH_NAME}"
    if [ -n "$ISSUE_SOURCE" ]; then
        log_info "Issue source: ${ISSUE_SOURCE} (cross-repo)"
    fi
    log_info "Max iterations: ${MAX_ITERATIONS}"
    
    # Extract owner/repo from target repo (for cloning)
    local target_owner_repo
    target_owner_repo=$(extract_owner_repo "$REPO_URL")
    log_info "Target owner/repo: ${target_owner_repo}"
    
    # Determine where to fetch the issue from
    local issue_owner_repo
    if [ -n "$ISSUE_SOURCE" ]; then
        issue_owner_repo="$ISSUE_SOURCE"
        log_info "Fetching issue from: ${issue_owner_repo}"
    else
        issue_owner_repo="$target_owner_repo"
    fi
    
    # Fetch issue and comments from the issue source repo
    local issue_json comments_json
    issue_json=$(fetch_issue "$issue_owner_repo" "$ISSUE_ID")
    comments_json=$(fetch_comments "$issue_owner_repo" "$ISSUE_ID")

    # Only text from trusted authors reaches Claude
    local issue_author_association
    issue_author_association=$(echo "$issue_json" | jq -r '.author_association // ""')
    if ! is_trusted_association "$issue_author_association"; then
        log_error "Issue author association '${issue_author_association:-unknown}' is not in TRUSTED_AUTHOR_ASSOCIATIONS (${TRUSTED_AUTHOR_ASSOCIATIONS})"
        exit 1
    fi

    local all_comment_count trusted_comment_count
    all_comment_count=$(echo "$comments_json" | jq 'if type == "array" then length else 0 end')
    comments_json=$(echo "$comments_json" | filter_trusted_comments)
    trusted_comment_count=$(echo "$comments_json" | jq 'length')
    if [ "$trusted_comment_count" -lt "$all_comment_count" ]; then
        log_warn "Ignoring $((all_comment_count - trusted_comment_count)) comment(s) from authors outside TRUSTED_AUTHOR_ASSOCIATIONS"
    fi
    
    local issue_title
    issue_title=$(echo "$issue_json" | jq -r '.title')
    log_success "Fetched issue: ${issue_title}"
    
    # Setup workspace and authentication
    setup_ssh
    setup_gh_cli
    
    # Check write access and fork if needed
    fork_repo_if_needed "$target_owner_repo"
    
    # Clone the appropriate repo (fork or original)
    local clone_url
    if [ "$USING_FORK" = true ]; then
        clone_url="$FORK_URL"
        log_info "Cloning from fork: ${clone_url}"
    else
        clone_url="$REPO_URL"
        log_info "Cloning from original: ${clone_url}"
    fi
    
    clone_repo "$clone_url" "$WORKDIR"
    
    # If using fork, add upstream remote
    if [ "$USING_FORK" = true ]; then
        log_info "Adding upstream remote..."
        git remote add upstream "$REPO_URL" || true
        git fetch upstream || true
    fi
    
    setup_branch "$BRANCH_NAME"
    
    # Generate prompt
    local prompt_file="${WORKDIR}/prompt.md"
    generate_prompt "$issue_json" "$comments_json" "$ISSUE_ID" "$ISSUE_SOURCE" > "$prompt_file"
    log_info "Generated prompt file: ${prompt_file}"
    
    # Main loop
    local iteration=1
    local output_file="${WORKDIR}/claude_output.txt"
    local all_output_file="${WORKDIR}/claude_all_output.txt"
    local task_complete=false
    
    # Initialize all output file
    : > "$all_output_file"
    
    while [ $iteration -le $MAX_ITERATIONS ]; do
        log_info "=== Iteration ${iteration}/${MAX_ITERATIONS} ==="
        
        # Run Claude
        if run_claude "$prompt_file" "$output_file"; then
            log_success "Claude execution completed"
        else
            log_warn "Claude returned non-zero exit code"
        fi
        
        # Append to all output and parse cost
        cat "$output_file" >> "$all_output_file"
        parse_claude_cost "$output_file"
        
        # Check for completion
        if is_task_complete "$output_file"; then
            log_success "Task completion marker detected!"
            task_complete=true
            break
        fi
        
        log_info "Task not yet complete, continuing..."
        
        # Update prompt for continuation
        cat >> "$prompt_file" << EOF

---
## Continuation (Iteration ${iteration})

The previous iteration did not complete the task. Please continue working on the implementation.
Remember to output ${COMPLETION_MARKER} when you're done.
EOF
        
        iteration=$((iteration + 1))
        
        if [ $iteration -le $MAX_ITERATIONS ]; then
            log_info "Waiting ${ITERATION_DELAY}s before next iteration..."
            sleep "$ITERATION_DELAY"
        fi
    done
    
    # Commit, push, and create PR
    local success=true
    if [ "$task_complete" = true ]; then
        commit_and_push "$ISSUE_ID" "$BRANCH_NAME" "$ISSUE_SOURCE"
        create_pull_request "$ISSUE_ID" "$BRANCH_NAME" "$ISSUE_SOURCE" "$target_owner_repo" "$issue_title"
        log_success "=== Ralph completed successfully! ==="
    else
        log_warn "Max iterations reached without completion marker"
        log_info "Attempting to commit any changes made..."
        commit_and_push "$ISSUE_ID" "$BRANCH_NAME" "$ISSUE_SOURCE" || true
        # Still try to create PR even if max iterations reached
        create_pull_request "$ISSUE_ID" "$BRANCH_NAME" "$ISSUE_SOURCE" "$target_owner_repo" "$issue_title" || true
        success=false
        log_warn "=== Ralph finished with warnings ==="
    fi
    
    # Print cost report
    format_cost_report
    
    # Post comment to issue
    post_issue_comment "$issue_owner_repo" "$ISSUE_ID" "$PR_URL" "" "$success"
    
    if [ "$success" = false ]; then
        exit 1
    fi
}

# Run main (skipped when the script is sourced, e.g. by tests)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main
fi

