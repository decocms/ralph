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
    
    # Run Claude with the prompt, capturing output
    # Using --print for non-interactive mode and --dangerously-skip-permissions for automation
    claude --print \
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
    
    local issue_title
    issue_title=$(echo "$issue_json" | jq -r '.title')
    log_success "Fetched issue: ${issue_title}"
    
    # Setup workspace
    setup_ssh
    clone_repo "$REPO_URL" "$WORKDIR"
    setup_branch "$BRANCH_NAME"
    
    # Generate prompt
    local prompt_file="${WORKDIR}/prompt.md"
    generate_prompt "$issue_json" "$comments_json" "$ISSUE_ID" "$ISSUE_SOURCE" > "$prompt_file"
    log_info "Generated prompt file: ${prompt_file}"
    
    # Main loop
    local iteration=1
    local output_file="${WORKDIR}/claude_output.txt"
    local task_complete=false
    
    while [ $iteration -le $MAX_ITERATIONS ]; do
        log_info "=== Iteration ${iteration}/${MAX_ITERATIONS} ==="
        
        # Run Claude
        if run_claude "$prompt_file" "$output_file"; then
            log_success "Claude execution completed"
        else
            log_warn "Claude returned non-zero exit code"
        fi
        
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
    
    # Commit and push
    if [ "$task_complete" = true ]; then
        commit_and_push "$ISSUE_ID" "$BRANCH_NAME" "$ISSUE_SOURCE"
        log_success "=== Ralph completed successfully! ==="
        log_info "Branch '${BRANCH_NAME}' is ready for pull request"
    else
        log_warn "Max iterations reached without completion marker"
        log_info "Attempting to commit any changes made..."
        commit_and_push "$ISSUE_ID" "$BRANCH_NAME" "$ISSUE_SOURCE" || true
        log_warn "=== Ralph finished with warnings ==="
        exit 1
    fi
}

# Run main
main

