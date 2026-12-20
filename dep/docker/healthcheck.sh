#!/bin/bash
# Deliberately cheap: this runs every 30s forever. Deep checks live in
# coder-doctor, which runs on demand.
pgrep -x sshd >/dev/null 2>&1 || exit 1
for c in node pa pac codex pwsh; do
    command -v "$c" >/dev/null 2>&1 || exit 1
done
exit 0
