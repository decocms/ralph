#!/bin/bash
# Ralph - Run Claude Code as a Kubernetes Job using Helm
#
# Usage: ./ralph.sh <target-repo> <issue> <branch-name>
# 
# The issue can be:
#   - A number (e.g., 226) - fetches from target repo
#   - A full URL (e.g., https://github.com/org/repo/issues/123) - fetches from that repo
#
# Examples:
#   ./ralph.sh git@github.com:deco-sites/storefront.git 226 fix/issue-226
#   ./ralph.sh git@github.com:org1/repo1.git https://github.com/org2/repo2/issues/42 fix/cross-repo

set -e

# Configuration - override these with environment variables
NAMESPACE="${NAMESPACE:-default}"
CHART_PATH="${CHART_PATH:-./charts/ralph}"
IMAGE_REPO="${IMAGE_REPO:-ghcr.io/decocms/ralph}"
IMAGE_TAG="${IMAGE_TAG:-latest}"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

usage() {
    echo "Usage: $0 <target-repo> <issue> <branch-name>"
    echo ""
    echo "Arguments:"
    echo "  target-repo   GitHub repository URL (SSH format) - where code changes go"
    echo "  issue         GitHub issue number OR full issue URL"
    echo "  branch-name   Branch name for the fix"
    echo ""
    echo "Examples:"
    echo "  # Issue from same repo"
    echo "  $0 git@github.com:deco-sites/storefront.git 226 fix/issue-226"
    echo ""
    echo "  # Issue from different repo (cross-repo)"
    echo "  $0 git@github.com:org1/code-repo.git https://github.com/org2/issues-repo/issues/42 fix/issue-42"
    echo ""
    echo "Environment variables:"
    echo "  NAMESPACE     Kubernetes namespace (default: default)"
    echo "  CHART_PATH    Path to Helm chart (default: ./charts/ralph)"
    echo "  IMAGE_REPO    Container image repository"
    echo "  IMAGE_TAG     Container image tag (default: latest)"
    exit 1
}

# Check for Helm
if ! command -v helm &> /dev/null; then
    echo -e "${RED}[ERROR]${NC} Helm is not installed. Please install Helm first."
    echo "  https://helm.sh/docs/intro/install/"
    exit 1
fi

# Check arguments
if [[ $# -lt 3 ]]; then
    usage
fi

TARGET_REPO="$1"
ISSUE_ARG="$2"
BRANCH_NAME="$3"

# Parse issue argument - can be a number or a full URL
if [[ "$ISSUE_ARG" =~ ^https://github\.com/([^/]+)/([^/]+)/issues/([0-9]+) ]]; then
    # Full URL: https://github.com/owner/repo/issues/123
    ISSUE_OWNER="${BASH_REMATCH[1]}"
    ISSUE_REPO="${BASH_REMATCH[2]}"
    ISSUE_ID="${BASH_REMATCH[3]}"
    ISSUE_SOURCE="${ISSUE_OWNER}/${ISSUE_REPO}"
elif [[ "$ISSUE_ARG" =~ ^[0-9]+$ ]]; then
    # Just a number - use target repo
    ISSUE_ID="$ISSUE_ARG"
    ISSUE_SOURCE=""
else
    echo -e "${RED}[ERROR]${NC} Invalid issue format: $ISSUE_ARG"
    echo "Must be a number (e.g., 226) or a GitHub URL (e.g., https://github.com/org/repo/issues/42)"
    exit 1
fi

# Generate unique release name
RELEASE_NAME="ralph-issue-${ISSUE_ID}-$(date +%s)"

echo -e "${BLUE}[INFO]${NC} Creating Ralph job for issue #${ISSUE_ID}"
echo -e "${BLUE}[INFO]${NC} Target repository: ${TARGET_REPO}"
if [[ -n "$ISSUE_SOURCE" ]]; then
    echo -e "${BLUE}[INFO]${NC} Issue source: ${ISSUE_SOURCE} (cross-repo)"
fi
echo -e "${BLUE}[INFO]${NC} Branch: ${BRANCH_NAME}"
echo -e "${BLUE}[INFO]${NC} Namespace: ${NAMESPACE}"
echo -e "${BLUE}[INFO]${NC} Release name: ${RELEASE_NAME}"

# Build Helm set arguments
HELM_ARGS=(
    "--set" "job.repo=${TARGET_REPO}"
    "--set" "job.issueId=${ISSUE_ID}"
    "--set" "job.branch=${BRANCH_NAME}"
    "--set" "image.repository=${IMAGE_REPO}"
    "--set" "image.tag=${IMAGE_TAG}"
    "--namespace" "${NAMESPACE}"
)

if [[ -n "$ISSUE_SOURCE" ]]; then
    HELM_ARGS+=("--set" "job.issueSource=${ISSUE_SOURCE}")
fi

# Install Helm release
echo -e "${BLUE}[INFO]${NC} Installing Helm release..."
helm install "${RELEASE_NAME}" "${CHART_PATH}" "${HELM_ARGS[@]}"

echo -e "${GREEN}[SUCCESS]${NC} Job created: ${RELEASE_NAME}"
echo ""
echo -e "${BLUE}[INFO]${NC} To follow logs:"
echo "  kubectl logs -f job/${RELEASE_NAME}-issue-${ISSUE_ID} -n ${NAMESPACE}"
echo ""
echo -e "${BLUE}[INFO]${NC} To check status:"
echo "  kubectl get job ${RELEASE_NAME}-issue-${ISSUE_ID} -n ${NAMESPACE}"
echo ""
echo -e "${BLUE}[INFO]${NC} To delete the release:"
echo "  helm uninstall ${RELEASE_NAME} -n ${NAMESPACE}"
