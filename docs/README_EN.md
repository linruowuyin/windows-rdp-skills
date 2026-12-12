<div align="center">

# windows-rdp-skills

[![License](https://img.shields.io/github/license/linruowuyin/windows-rdp-skills?label=License&color=orange)](../LICENSE)
[![Stars](https://img.shields.io/github/stars/linruowuyin/windows-rdp-skills?label=Stars&color=yellow)](https://github.com/linruowuyin/windows-rdp-skills/stargazers)

**Keep the physical session for your keyboard-and-mouse automation script, and work from a separate remote session.**

</div>

---

<div align="center">

[简体中文](../README.md) | **English**

</div>

---

The usual problem: a script runs on the machine and grabs the mouse and keyboard, so nobody can use the computer. Open a second session and the script keeps running in the physical one while you work over RDP in another. Multiple people sharing one machine is the same mechanism, just a rarer use case.

Two skills live here: the deployment one at the repository root, and a read-only checkup inside `checkup/`. The checkup comes along with the clone; you don't install it separately.

👉 [Install](#install) · [Usage](#usage) · [Double-click setup](#double-click-setup-no-agent) · [Undo](#undoing-a-deployment) · [vs DesktopTwin](#compared-with-desktoptwin) · [Troubleshooting](#troubleshooting)

## Features

* Main path is an in-memory patch: only the `TermService` process memory is written, so the hash and signature of `termsrv.dll` on disk stay unchanged
* rdpwrap as the fallback route: taken when the main path cannot obtain a PDB. If the community ini has no entry for your build, offsets are computed locally
* Checkup needs no admin rights, is read-only, and returns in seconds
* A scheduled task re-applies the patch at boot; a Windows update that swaps the dll triggers an offset recompute
* Registry snapshot before deploying, so you can roll back
* Change report after deploying: which keys changed, their original values, which step failed
* An elevation channel you set up once, after which deploy, repair, restore and uninstall need no clicks
* Desktop shortcuts for one-click connect (loopback or LAN), with the password stored in Credential Manager

## Requirements

1. Windows 10 or 11, x64 client edition. Server has native multi-session and needs no patch
2. PowerShell 5.1, included with Windows
3. Admin rights for deploy, restore and uninstall. The checkup does not need them

Windows Home is supported too: switch it to Pro first (`upgrade_edition.ps1` changes the edition without activating), then use the main path; or take the rdpwrap route directly. Concurrent sessions for the same account only work on the rdpwrap route; rdpmulti displaces the earlier one.

## Install

Three commands. Pick the one for your host.

**WorkBuddy**

```powershell
git clone https://github.com/linruowuyin/windows-rdp-skills "$env:USERPROFILE\.workbuddy\skills\windows-rdp-multiuser"
```

**Claude Code**

```bash
git clone https://github.com/linruowuyin/windows-rdp-skills ~/.claude/skills/windows-rdp-multiuser
```

Or via the plugin marketplace: `/plugin marketplace add linruowuyin/windows-rdp-skills`.

**Codex / Cursor**

```bash
git clone https://github.com/linruowuyin/windows-rdp-skills
```

These hosts don't scan `skills/`, so clone anywhere and point the agent at `AGENTS.md` at the repository root.

Start a new session afterwards. The skill list is scanned once when a session starts; an already-running session won't pick up a newly cloned directory.

Without git, use the zip. The example below targets WorkBuddy; for other hosts replace `$dst` with the path from the command above:

```powershell
$z = "$env:TEMP\rdp.zip"; $d = "$env:TEMP\rdp"
$dst = "$env:USERPROFILE\.workbuddy\skills\windows-rdp-multiuser"
Invoke-WebRequest 'https://codeload.github.com/linruowuyin/windows-rdp-skills/zip/HEAD' -OutFile $z
Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue
Expand-Archive $z $d -Force
New-Item -ItemType Directory -Force -Path (Split-Path $dst) | Out-Null
Move-Item (Get-ChildItem $d -Directory | Select-Object -First 1).FullName $dst
```

The target must not exist yet. Neither `git clone` nor `Move-Item` overwrites an existing directory.

Upgrade with `git -C <the path above> pull`, or redo the zip steps.

The checkup lives in `checkup\` and is cloned along with the main skill. Copy it to a sibling directory only if you want it listed as its own triggerable skill, for example to run checkups for someone else without the deployment skill:

```powershell
Copy-Item "$env:USERPROFILE\.workbuddy\skills\windows-rdp-multiuser\checkup" `
          "$env:USERPROFILE\.workbuddy\skills\windows-rdp-checkup" -Recurse
```

## Usage

Run the checkup first, then deploy. The checkup is read-only, needs no admin rights, and its symptom codes map directly to the repair actions in the deployment skill.

| | What it does | Rights | Entry point |
|---|---|---|---|
| **Checkup** | Whether a second independent session is possible, what's missing, what to do next | User | `checkup\scripts\checkup.ps1` |
| **Deploy** | Opens the second session and leaves the physical one to your script | Admin | `scripts\deploy_rdpmulti.ps1` |
| **Restore** | Back to the state before the last deployment, elevation channel kept | Admin | `prepare_run.ps1 -Action restore` |
| **Uninstall** | Back to the state before the first deployment, channel deregistered too | Admin | `prepare_run.ps1 -Action uninstall` |

Tell your agent "set up multi-user remote desktop" and it takes it from there. The order is fixed: patch and verify first, ask for credentials only after that passes. If the patch fails verification, no account is created, so you never end up with a user that can't connect.

A successful run prints `RESULT: PASS`. Connect with `mstsc` to your LAN IP on port 3389 using the account just created.

If you'd rather not type the address each time, let it generate the shortcuts. No system changes, no admin rights:

```powershell
$env:RDP_PASSWORD='your-password'; scripts\setup_clients.ps1
```

Two shortcuts appear on the desktop. Double-click to connect; the password is already in Credential Manager:

| Shortcut | Who it's for |
|---|---|
| `RDP-本机自连.rdp` | No second machine needed. Your script keeps the physical session, you work in the second one |
| `RDP-局域网.rdp` | Another device connecting in (phone, tablet, another PC) |

The loopback shortcut uses `127.0.0.2`. `127.0.0.1` is treated by mstsc as "connecting to itself" and is either refused or reuses the console session; another address in the loopback range makes the system see a different machine.

Note: the generated shortcut names are Chinese. Rename them if you prefer.

## Double-click setup (no agent)

Two `.cmd` files at the repository root:

| File | What it does |
|---|---|
| `部署.cmd` | Asks for an account and password, snapshots, enables Remote Desktop, applies the patch, then prints the connection details |
| `撤销部署.cmd` | Menu: restore / full uninstall / remove the patch only |

Double-click, accept the UAC prompt, then leave it alone. It prints the connection details when done.

No network access required. Patch offsets, PDB files and installers are in `assets\`; the community ini is in the repository too.

Machines deployed by an agent can be undone with `撤销部署.cmd` as well.

If your `termsrv.dll` is very new and no local offset matches, it says so instead of failing silently.

Note: these scripts and their output are in Chinese.

## Undoing a deployment

Deleting the directory does not undo a deployment. The account, session policy, firewall rule, scheduled task and elevation channel all remain, and the scripts that would clean them up are gone with the directory.

```powershell
scripts\prepare_run.ps1 -Action restore     # back to before the last deployment, channel kept
scripts\prepare_run.ps1 -Action uninstall   # back to before the first deployment, channel deregistered
```

The two differ only in which point in time you return to:

| | Snapshot used | Elevation channel | Runtime artifacts | When to use |
|---|---|---|---|---|
| `restore` | Before the last deployment | Kept | Kept | You finished testing and may deploy again |
| `uninstall` | The oldest one | Deregistered | Cleared | The machine should carry no trace |

Uninstall deliberately uses the oldest snapshot. If the machine went through deploy → partial restore → deploy again, the most recent snapshot already records leftovers from earlier rounds, so restoring from it treats those leftovers as the original state. This bit us in testing: `fDenyTSConnections` was `1` in the oldest snapshot (Remote Desktop was off), but the two later snapshots recorded `0`, because deployment had set it to 0 first and the snapshot then treated 0 as the pre-deployment state.

The result is `UNINSTALLED` (clean) or `UNINSTALLED_PARTIAL` (some items couldn't be removed; the log lists them). If no snapshot is found at all you get `NO_SNAPSHOT` and nothing is touched. The elevation channel is deregistered last, since everything before it depends on running without prompts; deregistering early means manual UAC for the rest.

There's a lighter action too: `maintain.ps1 -Action remove-patch` only deregisters the scheduled task and restarts TermService to drop the in-memory patch. It leaves the registry, accounts and firewall alone. It is not shorthand for `uninstall`.

Once the deployment is undone, remove the directory:

```powershell
Remove-Item "$env:USERPROFILE\.workbuddy\skills\windows-rdp-multiuser" -Recurse -Force
```

Don't do it the other way round.

## Compared with DesktopTwin

If all you need is "one machine, one account, one more desktop to run things in", [batvbs/DesktopTwin](https://github.com/batvbs/DesktopTwin) (GPL-3.0) is probably a better fit. It's lighter and doesn't work around licensing.

| | This skill (memory patch) | DesktopTwin (child session) |
|---|---|---|
| Mechanism | In-memory patch of `termsrv.dll` removing the single-session limit | `WTSEnableChildSessions` plus `MsRdpClient10.ConnectToChildSession`, with the frame embedded in a window |
| Touches system files | No | No |
| Works around a restriction | **Yes**, may conflict with Microsoft licensing | No, only uses capabilities the OS exposes |
| Connect from another device | Yes, standard RDP | No, localhost only |
| Multiple users at once | Yes | No, current user only |
| Multiple monitors | Yes | No, fixed at 1920×1080 |
| Session persists across disconnect | Yes, reconnect keeps processes running | No, disconnect logs the session out |
| HDR / audio / USB / printer redirection | Yes | No |
| Image | Compressed by the RDP protocol, visible blocking in fast motion | Direct mapping, lossless |
| Input latency | Extra 1–3 ms for a human operating the remote desktop | Close to zero |
| Memory | About 50–100 MB (RDP client and buffers) | About 10–20 MB |
| Frame rate | Limited by the encoding frame rate (configurable) | Limited by the child session's DWM refresh, usually 60 fps |
| Privilege isolation | Full user isolation | Same user, shared token |
| Antivirus | May flag it (DLL injection and memory patching) | Plain API calls, low risk |
| Auto-start after reboot | Yes, SYSTEM scheduled task | Manual, admin needed each time |
| Windows updates | A new dll means recomputing offsets (the boot task does it) | Unaffected |
| Relationship with RDP Wrapper | Can coexist (the patch never touches `ServiceDll`) | **Mutually exclusive**: it checks whether `ServiceDll` was hijacked and exits with an error if so |

Some of the image, latency and memory figures come from the measurements in [BetterGI #3409](https://github.com/babalae/better-genshin-impact/issues/3409). That thread also corrects a common misreading: the latency difference only applies to a human operating the remote desktop. Programs running inside the session inject input with `SendInput` and feel the same either way.

For running a script or idling a game on the same machine, use DesktopTwin. To connect from a phone or another PC, to have two people using the machine, or to have it work unattended after a reboot, this skill is the only option.

Don't install both. They both manipulate sessions and interfere when active at the same time. Run `uninstall` before switching.

> DesktopTwin details come from its README and the measurements in BetterGI #3409, as of December 2026. This project uses none of its code; the comparison is for reference only.

## Safety notes

- Passwords travel only through environment variables. They never appear on a command line, in logs, or in snapshots
- A new account is added to Remote Desktop Users only. Admin membership requires an explicit `-AsAdmin`
- Accounts are created with password-never-expires and account-never-expires. RDP is often used for long-running unattended setups, and an expired password only produces "wrong password", which is easily mistaken for a locked account. The trade-off is a credential that never expires on its own: remove it with `remove-user` or `uninstall` when you no longer need it. Deleting the directory is not enough
- Every write is preceded by a snapshot, and `restore.ps1` can roll back using it
- The main path does not alter the signature or hash of any system file

How elevation works, why the channel isn't a backdoor, and how the password crosses process boundaries are covered in [`references/elevation.md`](../references/elevation.md) (Chinese).

## Troubleshooting

Start with the checkup. No admin rights needed: `checkup\scripts\checkup.ps1`, then read `RESULT` and the symptom codes.

For a machine that's already deployed, run `scripts\self_heal.ps1 -Check` and add `-Fix` to let it repair.

If that doesn't help, run `scripts\self_heal.ps1 -Report` and attach the generated report to an issue.

## Feedback

Bugs, suggestions and usage questions: `github.com/linruowuyin/windows-rdp-skills/issues`

Attaching the output of `scripts\self_heal.ps1 -Report` is the fastest route. The report already strips user names, passwords and the computer name.

Pull requests welcome: `github.com/linruowuyin/windows-rdp-skills/pulls`. Submitting through an agent is fine too, as long as the description says what changed and why.

## License

The **original parts** of this repository may not be used commercially, nor redistributed for payment in any form.

- **Allowed**: personal use, study, teaching, research, non-profit projects. Free redistribution must keep the copyright and this notice
- **Not allowed**: charging under names like "handling fee", "packaging fee" or "cloud drive membership", or bundling into paid resource packs, paid courses or members-only groups
- **Not allowed**: paid resale, proxy purchase, proxy download, or "installation included" offers on marketplaces such as Xianyu, Taobao, Pinduoduo, Zhuanzhuan, Weidian, Xiaohongshu or Douyin Shop

Commercial use or paid distribution requires prior written permission from the author. Full text in [`LICENSE`](../LICENSE).

Files under `assets/` and `knowledge/` are third-party artifacts with their own licenses:

| Component | License |
|---|---|
| rdpmulti v0.3.0 | MIT © 2026 31i45 |
| RDP Wrapper (sebaxakerhtc MOD) | Apache-2.0, derived from stascorp/rdpwrap, credits to Stas'M and sebaxakerhtc |
| RDPWrap Offset Finder | MIT © 2024 bobo |

Per-component sources, attribution requirements and full license texts are in [`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md).

> Multi-session capability relies on third-party runtime modification of `termsrv.dll`, which may conflict with Microsoft's licensing terms. Use it only on hardware you own and within licenses you hold.

## Development

```
scripts/        deploy, restore, uninstall, self-heal, reporting, repo self-check (plain PowerShell 5.1)
references/     troubleshooting, command reference, ecosystem notes, elevation internals
assets/         rdpmulti, OffsetFinder, RDPW installer
knowledge/      community ini cache and self-heal history
licenses/       full third-party license texts
checkup/        read-only checkup skill, installable on its own
SKILL.md        deployment skill entry point (what the agent reads)
```

Run the same checks CI runs before pushing:

```powershell
powershell -NoProfile -File scripts\check.ps1
```

It validates PowerShell syntax, PS1 encoding, the three version fields, and documentation anchors and relative links. Conventions are in [`CONTRIBUTING.md`](CONTRIBUTING.md) (Chinese).

For hosts that don't auto-load skills (Gemini CLI, OpenCode, Cline and similar), feed `SKILL.md` to the model as a system prompt. Hosts that read `AGENTS.md` (Codex, Cursor) just need the repository.
