#!/usr/bin/env bash
# Dry-run one component's semantic-release with the exact command and Node
# version its release-<component>.yml pins, so a Node, semantic-release or
# preset bump is proven before it merges instead of at the next real release.
#
# Usage:
#   .github/scripts/release-dry-run.sh <component>                       # run on the node in PATH
#   .github/scripts/release-dry-run.sh --print-node-version <component>  # print the pinned version
#
# The run happens in a throwaway clone with one extra `fix(<component>)` commit,
# so every component has a pending release and generateNotes always executes.
# The remote is a local bare repo, so nothing is pushed and no token is needed;
# @semantic-release/github is left out because its verifyConditions needs a
# real GitHub remote and a token that can push.
set -euo pipefail

print_node_version=false
if [[ "${1:-}" == "--print-node-version" ]]; then
  print_node_version=true
  shift
fi

component="${1:-}"
if [[ ! "$component" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
  echo "usage: $0 [--print-node-version] <component>" >&2
  exit 2
fi

root=$(git rev-parse --show-toplevel)
workflow="$root/.github/workflows/release-$component.yml"
config="$root/releases/$component/.releaserc.js"
for file in "$workflow" "$config"; do
  [[ -f "$file" ]] || { echo "::error::missing $file" >&2; exit 1; }
done

pinned_node=$(yq '.jobs.release.steps[] | select(.name == "Setup Node.js") | .with."node-version"' "$workflow")
pinned_command=$(yq '.jobs.release.steps[] | select(.name == "Run semantic-release") | .run' "$workflow")

if [[ ! "$pinned_node" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
  echo "::error file=$workflow::node-version '$pinned_node' is not a plain version number" >&2
  exit 1
fi
# Exact package versions only: the dry run must test what the release runs.
if [[ ! "$pinned_command" =~ ^npx(\ --package\ (@[a-z0-9-]+/)?[a-z0-9.-]+@[0-9]+\.[0-9]+\.[0-9]+)+\ semantic-release$ ]]; then
  echo "::error file=$workflow::semantic-release command is not 'npx --package <name>@<x.y.z>... semantic-release': $pinned_command" >&2
  exit 1
fi

if $print_node_version; then
  echo "$pinned_node"
  exit 0
fi

actual_node=$(node --version)
if [[ "$actual_node" != "v$pinned_node" && "$actual_node" != "v$pinned_node."* ]]; then
  echo "::error::node $actual_node does not match the pinned node-version $pinned_node in $workflow" >&2
  exit 1
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

git clone --quiet --no-hardlinks "$root" "$tmp/work"
cd "$tmp/work"
git checkout --quiet -B main
# The clone holds committed content only; test uncommitted config edits too.
cp -R "$root/releases/." releases/
git -c user.name="release dry run" -c user.email="dry-run@example.invalid" -c commit.gpgsign=false \
  commit --quiet --no-verify --allow-empty -m "fix($component): release dry run"
git clone --quiet --bare "$tmp/work" "$tmp/remote.git"

mkdir releases/.dry-run
cat > releases/.dry-run/.releaserc.js <<EOF
'use strict';
const base = require('../$component/.releaserc.js');
const pluginName = (plugin) => (Array.isArray(plugin) ? plugin[0] : plugin);
module.exports = {
  ...base,
  plugins: base.plugins.filter((plugin) => pluginName(plugin) !== '@semantic-release/github'),
};
EOF

read -ra argv <<<"$pinned_command"
log="$tmp/semantic-release.log"
cd releases/.dry-run
# Without GITHUB_ACTIONS, env-ci reads the branch (main) from git rather than
# from the PR or renovate/** ref that triggered the run.
env -u GITHUB_ACTIONS "${argv[@]}" --dry-run --repository-url "file://$tmp/remote.git" 2>&1 | tee "$log"

# "next release version is" also matches a first release ("There is no
# previous release, the next release version is 1.0.0").
for expected in 'next release version is' 'Completed step "generateNotes"'; do
  if ! grep -qF "$expected" "$log"; then
    echo "::error::semantic-release dry run for $component did not log '$expected'" >&2
    exit 1
  fi
done
echo "Dry run for $component passed on node $actual_node"
