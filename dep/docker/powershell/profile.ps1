# AllUsersAllHosts PowerShell profile - IMAGE-OWNED.
#
# $HOME/.config/powershell is the coder-config VOLUME, so a per-user profile
# cannot be baked into the image at that path at all - it would be masked at
# runtime, the same trap as the compat plugin. $PSHOME is
# image state, which makes this the only profile a rebuild can actually ship.
# A user profile still wins, because PowerShell loads AllUsers first and
# CurrentUser last.
#
# EVERYTHING here is wrapped. A profile that throws breaks every `pwsh` in the
# container - including the ones dep/scripts/test.ps1 and coder-doctor shell out to -
# and breaks them with a stack trace rather than anything you could act on.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingInvokeExpression', '',
    Justification = 'oh-my-posh init emits PowerShell that has to run in THIS scope to define the prompt function. Piping it to Invoke-Expression is the only form upstream supports.')]
param()

try {
    # Interactive console sessions ONLY. `pwsh -c '...'` with its output piped
    # somewhere - which is every pwsh call in the Dockerfile, in coder-doctor
    # and in test.ps1 - gets nothing: a prompt that will never be drawn is pure
    # startup cost, and a stray write to stdout would corrupt the caller.
    if ($Host.Name -eq 'ConsoleHost' -and -not [Console]::IsOutputRedirected) {
        # Absolute paths on purpose. A `pwsh` reached through a bare
        # `docker exec` has the Dockerfile ENV PATH, but one started from cron
        # or from a stripped environment may not, and a profile that depends on
        # PATH resolution fails in the least obvious way possible.
        $cfg = & /usr/local/bin/coder-posh-theme
        if ($LASTEXITCODE -eq 0 -and $cfg) {
            & /usr/local/bin/oh-my-posh init pwsh --config $cfg | Invoke-Expression
        }
    }
} catch {
    # A missing binary or an unreadable theme costs the prompt and nothing else.
    # Reported rather than swallowed: silence here is how someone spends an hour
    # on "why does pwsh look different in this container".
    Write-Warning "coder: oh-my-posh prompt not initialised: $($_.Exception.Message)"
}
