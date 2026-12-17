#!/bin/sh
REPO="/usr/bin/datacore/bash"
BRANCH="main"

# Fetch only; no pull, so a diverged local branch never ends in a merge.
# --quiet: git reports "From <url> / * branch main -> FETCH_HEAD" on stderr
# on every run, which cron mails daily; errors are still printed.
if ! timeout 120 git -C "$REPO" fetch --quiet origin "$BRANCH"; then
    echo "ERROR: git fetch origin $BRANCH failed or timed out. Repository left unchanged."
    exit 1
fi

# Pin the fetched commit: a concurrent run (cron, check-cve, update-system,
# update-docker-all all call this script) could move origin/$BRANCH between
# the signature check and the reset.
REV=$(git -C "$REPO" rev-parse "origin/$BRANCH") || exit 1

# Opt-in signature check: once gpg.ssh.allowedSignersFile is configured
# (repository or system git config), only a signed commit from a listed key
# is accepted.
if [ -n "$(git -C "$REPO" config --get gpg.ssh.allowedSignersFile)" ]; then
    # verify-commit reports on stderr even when the signature is good: keep
    # it in stdout (the log) and send it to stderr only when the check fails
    if VERIFY=$(git -C "$REPO" verify-commit "$REV" 2>&1); then
        [ -z "$VERIFY" ] || echo "$VERIFY"
        echo "Signature of origin/$BRANCH verified."
    else
        [ -z "$VERIFY" ] || echo "$VERIFY" >&2
        echo "ERROR: signature of origin/$BRANCH could not be verified. Repository left unchanged." >&2
        exit 1
    fi
fi

# Same semantics as before: local changes are discarded, but say so only
# when there are any (modified tracked files or local commits).
if [ -n "$(git -C "$REPO" status --porcelain --untracked-files=no)" ] ||
    [ -n "$(git -C "$REPO" rev-list "$REV..HEAD")" ]; then
    echo "WARNING: local changes in $REPO are discarded."
fi

# --quiet: git's own "HEAD is now at ..." line is replaced by the message below
if git -C "$REPO" reset --quiet --hard "$REV"; then
    echo "Repository is at origin/$BRANCH ($(git -C "$REPO" log -1 --format='%h %s'))."
else
    echo "ERROR: git reset --hard origin/$BRANCH failed."
    exit 1
fi

# Execute link.sh if available
if [ -x "$REPO/link.sh" ]; then
    "$REPO/link.sh"
else
    echo "ERROR: link.sh cannot be executed."
    exit 1
fi
