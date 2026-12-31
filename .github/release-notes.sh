#!/usr/bin/env bash
# Print the text of a GitHub release: what changed (from CHANGELOG.md), then how
# to update and install. Usage: release-notes.sh <tag> <owner/repo>
set -Eeuo pipefail

TAG="${1:?usage: release-notes.sh <tag> <owner/repo>}"
REPO="${2:?usage: release-notes.sh <tag> <owner/repo>}"
VERSION="${TAG#v}"
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

# changelog_section <heading>: the text below '## <heading>'
changelog_section() {
  awk -v heading="## $1" '
    /^## / { on = ($0 == heading); next }
    on { text = text $0 "\n" }
    END { gsub(/^\n+|\n+$/, "", text); if (text != "") print text }
  ' CHANGELOG.md
}

CHANGES="$(changelog_section "$TAG")"
if [[ -z "$CHANGES" && "$TAG" == *-* ]]; then
  CHANGES="$(changelog_section "${TAG%%-*}")" # v0.3.0-rc.1 can use the entry of v0.3.0
fi
if [[ -z "$CHANGES" ]]; then
  printf "error: CHANGELOG.md has no '## %s' section, or it is empty\n" "$TAG" >&2
  exit 1
fi

# The newest earlier release that is not a prerelease; none in a shallow clone
PREVIOUS="$(git tag --list 'v*' --merged HEAD --sort=-v:refname 2>/dev/null \
  | awk -v tag="$TAG" '$0 != tag && !/-/ && !found { print; found = 1 }' || true)"

printf '%s\n\n' "$CHANGES"
if [[ -n "$PREVIOUS" ]]; then
  printf '**All changes:** [%s to %s](https://github.com/%s/compare/%s...%s)\n\n' \
    "$PREVIOUS" "$TAG" "$REPO" "$PREVIOUS" "$TAG"
fi

cat <<EOF
---

## Update

See [Updating](https://github.com/${REPO}/blob/${TAG}/docs/updating.md). Updating the CLI doesn't update the backup scripts on your server. If you use backups, run \`setup-backup.sh\` from this release again, keep your existing key and credentials, then run \`makeshack check\`.

## Install

Prepare a new host:

\`\`\`bash
curl -fsSLO https://github.com/${REPO}/releases/download/${TAG}/setup-host.sh
curl -fsSLO https://github.com/${REPO}/releases/download/${TAG}/SHA256SUMS.txt
sha256sum --ignore-missing -c SHA256SUMS.txt
less setup-host.sh
bash setup-host.sh                    # Add --set-low-ports for rootless :80/:443
\`\`\`

Install or update the CLI:

\`\`\`bash
curl -fsSLO https://github.com/${REPO}/releases/download/${TAG}/install.sh
curl -fsSLO https://github.com/${REPO}/releases/download/${TAG}/SHA256SUMS.txt
sha256sum --ignore-missing -c SHA256SUMS.txt
MAKESHACK_VERSION=${TAG} bash install.sh
makeshack --version                   # Prints: makeshack ${VERSION}
\`\`\`

<details>
<summary>Files in this release, and how to verify them</summary>

- \`makeshack-linux-x86_64\` and \`makeshack-linux-aarch64\`: static \`musl\` binaries
- \`install.sh\`: installs the right binary and checks its SHA-256
- \`setup-host.sh\`: prepares the host (packages, linger, optional low ports)
- \`setup-backup.sh\`: sets up the \`age\` public key, the storage and the backup scripts
- \`stack-backup.sh\` and \`stack-restore.sh\`: make and restore encrypted backups
- \`stack-backup.service\` and \`stack-backup.timer\`: reference units (\`makeshack apply\` generates yours)
- \`SHA256SUMS.txt\`: checksums of all files

\`\`\`bash
sha256sum --ignore-missing -c SHA256SUMS.txt
\`\`\`

To check that a file was built by this repository's release workflow, use the GitHub CLI:

\`\`\`bash
gh attestation verify makeshack-linux-x86_64 --repo ${REPO}
\`\`\`

</details>
EOF
