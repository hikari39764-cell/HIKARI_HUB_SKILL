# HIKARI Production Hub guard hook (keep this file ASCII-only: Windows PowerShell 5.1 reads
# BOM-less scripts in the system code page; all user-facing text lives in hub-messages.json).
#
# A repository belongs to a hub when its "origin" remote (owner/name) is a project in the person's project
# directory (the copy "hub projects" keeps in %USERPROFILE%\.hikari-hub\projects.json). Everywhere else this hook
# does nothing, except at the start of a session in a HIKARI game repository (Project.hikari) on a PC that has no
# hub key yet: then it says how to connect. Nothing is ever committed to the game repository: the
# agent's working files live in <repo>/.hikari-hub/, which the hub tool lists in .git/info/exclude.
#
#   session : SessionStart - tells the agent this repository is a hub project and what to do first.
#   edit    : PreToolUse (Edit / Write / MultiEdit / NotebookEdit) - no registered work, no edit;
#             no edits on the base / release branch or on anybody's own branch (work happens on work
#             branches); owner-protected files need the human's OK.
#   git     : PreToolUse (Bash / PowerShell) - merging or pushing into:
#               the person's own branch (members/<uid>.branch) - free;
#               somebody else's own branch                   - refused;
#               the base branch (default develop)                - anybody, with the human's OK every time;
#                 a member brings in their own branch, somebody else's own branch only the owner;
#               the release branch (default main)               - the owner only, and the human's OK every time;
#             creating a branch whose name breaks the hub's rule, or skipping the commit check (--no-verify), is
#             refused; before a commit or merge, the repository's commit-msg hook (lib/hub-git-check.ps1) is put in place.
#
# Whose branch is whose comes from the synced members (.hikari-hub/cache/members) and from
# .hikari-hub/me.json, which "hub whoami" / "hub sync" write. Without me.json the base and release
# branches fall back to asking.
#
# The guard fails open: if the hook itself breaks, work is not blocked.
param([string]$Mode = "edit")

. (Join-Path (Split-Path -Path $PSScriptRoot -Parent) "lib/hub-common.ps1")
. (Join-Path (Split-Path -Path $PSScriptRoot -Parent) "lib/hub-git-rules.ps1")

# Commands split where the shell runs the next one (; && || | newline).
function Get-Segments([string]$command) { return @($command -split '[;&|\r\n]+' | Where-Object { $_.Trim() }) }

# The names of the branches a command creates or renames to (git switch -c, checkout -b, branch, worktree add -b).
function Get-NewBranches([string]$command) {
    $names = New-Object Collections.ArrayList
    $git = '\bgit\s+(?:-[Cc]\s+\S+\s+)*'
    foreach ($segment in (Get-Segments $command)) {
        if ($segment -match ($git + '(?:switch|checkout)\s+(?:.*?\s)?-[cCbB]\s+["'']?([^\s"'']+)')) { [void]$names.Add($Matches[1]); continue }
        if ($segment -match ($git + 'worktree\s+add\s+(?:.*?\s)?-[bB]\s+["'']?([^\s"'']+)')) { [void]$names.Add($Matches[1]); continue }
        if ($segment -notmatch ($git + 'branch\s+(.+)$')) { continue }
        $words = @($Matches[1].Trim() -split '\s+' | ForEach-Object { $_.Trim('"', "'") } | Where-Object { $_ })
        if (-not $words.Count) { continue }
        if ($words[0] -match '^-(m|M|c|C|-move|-copy)$') {
            $rest = @($words | Select-Object -Skip 1 | Where-Object { $_ -notmatch '^-' })
            if ($rest.Count) { [void]$names.Add($rest[-1]) }
        } elseif ($words[0] -notmatch '^-') {
            [void]$names.Add($words[0])
        }
    }
    return @($names)
}

# True when a command would skip the commit check (--no-verify, commit -n, another hooks folder).
function Test-Bypass([string]$command) {
    if ($command -match 'core\.hooksPath') { return $true }
    foreach ($segment in (Get-Segments $command)) {
        if ($segment -notmatch '\bgit\b.*?\b(commit|merge|cherry-pick|revert)\b(.*)$') { continue }
        $verb = $Matches[1]; $rest = $Matches[2]
        if ($rest -match '--no-verify\b') { return $true }
        # commit -n is --no-verify (for merge, -n is --no-stat). Options before the message only: the message may say anything.
        if ($verb -eq "commit" -and (($rest -split '\s(?:-m|-F|--message|--file)\b', 2)[0] -match '(^|\s)-[a-zA-Z]*n[a-zA-Z]*(\s|$)')) { return $true }
    }
    return $false
}

# A pattern is a file, a folder ("Assets/Scenes/" or "Assets/Scenes"), or a wildcard ("*.psd").
function Test-PathMatch([string]$rel, $patterns) {
    foreach ($pattern in @($patterns)) {
        if (-not $pattern) { continue }
        $p = ([string]$pattern).Trim().Replace("\", "/") -replace '^\./', ''
        if (-not $p) { continue }
        if ($p.Contains("*")) {
            if ($rel -like $p) { return $true }
        } elseif ($p.EndsWith("/")) {
            if ($rel.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        } elseif ($rel -ieq $p -or $rel.StartsWith($p + "/", [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function Send-Decision([string]$decision, [string]$reason) {
    $out = @{ hookSpecificOutput = @{ hookEventName = "PreToolUse"; permissionDecision = $decision; permissionDecisionReason = $reason } }
    Write-Out ($out | ConvertTo-Json -Depth 4 -Compress)
    exit 0
}

try {
    $reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), $utf8)
    $raw = $reader.ReadToEnd()
    $event = $null
    if ($raw.Trim()) { $event = $raw | ConvertFrom-Json }
    $msg = Read-Json (Join-Path $PSScriptRoot "hub-messages.json")
    if (-not $msg) { exit 0 }

    $start = (Get-Location).Path
    $file = ""
    if ($Mode -eq "session") {
        if ($event -and $event.cwd) { $start = [string]$event.cwd }
    } elseif ($Mode -eq "git") {
        if (-not $event -or -not $event.tool_input) { exit 0 }
        $command = [string]$event.tool_input.command
        if (-not $command) { exit 0 }
        if ($event.cwd) { $start = [string]$event.cwd }
    } else {
        if (-not $event -or -not $event.tool_input) { exit 0 }
        $file = [string]$event.tool_input.file_path
        if (-not $file) { $file = [string]$event.tool_input.notebook_path }
        if (-not $file) { exit 0 }
        $start = Split-Path -Path $file -Parent
    }
    $root = Find-RepoRoot $start
    if (-not $root) { exit 0 }
    $gitDir = Get-GitDir $root
    if (-not $gitDir) { exit 0 }
    $hub = Find-Project $gitDir
    if (-not $hub -and $Mode -eq "session") {
        $keyFile = Join-Path $env:USERPROFILE ".hikari-hub\key.json"
        $age = Get-DirectoryAge
        if (-not (Test-Path -LiteralPath $keyFile)) {
            if (Test-Path -LiteralPath (Join-Path $root "Project.hikari")) { Write-Out ($msg.session_nokey -f (Get-ToolPath)) }
            exit 0
        }
        # Refresh the copy of the project directory: wait for it when there is none, in the background when it is old.
        $tool = Join-Path $pluginRoot "tools/hub.ps1"
        $refresh = @("-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", ('"' + $tool + '"'), "projects")
        if ($age -gt 99999) {
            $child = Start-Process -FilePath "powershell" -ArgumentList $refresh -WindowStyle Hidden -PassThru
            if ($child.WaitForExit(12000)) { $hub = Find-Project $gitDir }
        } elseif ($age -gt 12) {
            Start-Process -FilePath "powershell" -ArgumentList $refresh -WindowStyle Hidden | Out-Null
        }
    }
    if (-not $hub) { exit 0 }
    $active = Read-Json (Join-Path $root ".hikari-hub/active.json")
    $hasWork = [bool]($active -and $active.card)

    if ($Mode -eq "session") {
        $intro = $msg.session -f [string]$hub.name, (Get-ProjectUrl ([string]$hub.id)), (Get-ToolPath)
        if ($hasWork) {
            Write-Out ($intro + ($msg.session_active -f [string]$active.title, [string]$active.branch))
        } else {
            Write-Out ($intro + $msg.session_idle)
        }
        exit 0
    }

    $project = Read-Json (Join-Path $root ".hikari-hub/cache/settings/project.json")
    $base = "develop"
    if ($project -and $project.base_branch) { $base = [string]$project.base_branch }
    $release = "main"
    if ($project -and $project.release_branch) { $release = [string]$project.release_branch }
    $branch = Get-Branch $gitDir
    $me = Read-Json (Join-Path $root ".hikari-hub/me.json")
    $mine = ""
    if ($me -and $me.branch) { $mine = [string]$me.branch }
    # Everybody's own branch -> whose it is.
    $personal = @{}
    $folder = Join-Path $root ".hikari-hub/cache/members"
    if (Test-Path -LiteralPath $folder) {
        foreach ($item in (Get-ChildItem -LiteralPath $folder -Filter "*.json")) {
            $member = Read-Json $item.FullName
            if ($member -and $member.branch) { $personal[[string]$member.branch] = [string]$member.handle }
        }
    }
    if ($mine) { $personal[$mine] = [string]$me.handle }
    $guarded = @($release, $base) + @($personal.Keys | Where-Object { $_ -ne $base -and $_ -ne $release })

    if ($Mode -eq "git") {
        # Commit messages and branch names (lib/hub-git-rules.ps1): git's commit-msg hook checks every commit,
        # this checks a branch name before the branch exists.
        $gitData = Read-Json (Join-Path $pluginRoot "lib/git-check.json")
        if ($gitData) {
            if ($command -match '\bgit\b' -and (Test-Bypass $command)) { Send-Decision "deny" $gitData.messages.bypass }
            if ($command -match '\bgit\b.*\b(commit|merge|cherry-pick|revert)\b') { [void](Install-GitCheck $root) }
            $created = @(Get-NewBranches $command)
            if ($created.Count) {
                $rules = Get-GitCheckRules $root $gitData
                foreach ($name in $created) {
                    $why = Test-BranchName $name $rules
                    if ($why) { Send-Decision "deny" $why }
                }
            }
        }
        $target = ""
        $merged = ""
        if ($command -match '\bgh\s+pr\s+merge\b') { $target = "PR" }
        foreach ($m in [regex]::Matches($command, '\bgit\s[^;&|\r\n]*?\b(merge|push)(?![-\w])([^;&|\r\n]*)')) {
            if ($target) { break }
            $rest = $m.Groups[2].Value
            if ($m.Groups[1].Value -eq "merge") {
                if ($guarded -contains $branch) { $target = $branch; $merged = $rest }
            } else {
                foreach ($t in $guarded) {
                    if ($rest -match ('(^|[\s:+]|refs/heads/)' + [regex]::Escape($t) + '(\s|$)')) { $target = $t; break }
                }
                if (-not $target -and ($guarded -contains $branch) -and $rest -notmatch ':') { $target = $branch }
            }
        }
        if (-not $target) { exit 0 }
        if ($target -eq "PR") { Send-Decision "ask" ($msg.merge_pr -f $base, $release) }
        $isOwner = [bool]($me -and [bool]$me.owner)
        if ($target -eq $release) {
            if ($me -and -not $isOwner) { Send-Decision "deny" ($msg.not_owner -f $target, $base) }
            Send-Decision "ask" ($msg.merge_release -f $release, $base)
        }
        if ($target -eq $base) {
            # Members bring in their own branch; somebody else's own branch only the owner brings in.
            if ($me -and -not $isOwner -and $merged) {
                foreach ($t in @($personal.Keys)) {
                    if ($t -eq $mine -or $t -eq $base -or $t -eq $release) { continue }
                    if ($merged -match ('(^|[\s/])' + [regex]::Escape($t) + '(\s|$)')) { Send-Decision "deny" ($msg.others_to_base -f $t, $personal[$t], $base, $mine) }
                }
            }
            Send-Decision "ask" ($msg.merge_base -f $base, $mine)
        }
        if ($target -eq $mine) { exit 0 }
        Send-Decision "deny" ($msg.others_branch -f $target, $personal[$target])
    }

    $rel = $file.Substring($root.Length).TrimStart('\', '/').Replace("\", "/")
    # The agent's own working files (cache, records to push, active work) are always writable.
    if ($rel.StartsWith(".hikari-hub/", [StringComparison]::OrdinalIgnoreCase)) { exit 0 }

    if (-not $project) { Send-Decision "deny" $msg.no_sync }

    $requireCard = $true
    if ($null -ne $project.require_card) { $requireCard = [bool]$project.require_card }
    if ($requireCard) {
        if (-not $hasWork) { Send-Decision "deny" $msg.no_card }
        if ($branch -and ($guarded -contains $branch)) { Send-Decision "deny" ($msg.on_base -f $branch, [string]$active.branch) }
    }
    if (Test-PathMatch $rel $project.protected_paths) { Send-Decision "ask" ($msg.protected -f $rel) }
    exit 0
} catch {
    [Console]::Error.WriteLine("hub-hook: " + $_.Exception.Message)
    exit 0
}
