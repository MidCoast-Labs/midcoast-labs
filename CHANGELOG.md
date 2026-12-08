# Changelog

Two numbers, in `inventory/lab.yaml`:

- **`release`**: `LAB-<YYMMDD>-<NN>`, like the lab's machine and template names. Every
  merged change is a new release, with its own section here and a git tag of the same
  name. Each machine and template records the release (and commit) that built it.
- **`version`**: the **compatibility** number. It changes rarely, and says what an
  existing lab must do to take a release:
  - **major** (`2.0`): `site.yaml` must change (a new required value, or a changed meaning).
    `Test-LabInventory` says what's missing.
  - **minor** (`1.5`): the lab gains or changes a capability that an existing lab only gets
    by **rebuilding templates or replacing machines**: a new role or phase, a change baked
    into templates or into how machines are built, or a new optional `site.yaml` setting.
  - **neither**: everything else (fixes, docs, scripts). `git pull` and the next run is all
    it takes.

Every release section starts with what it needs: *nothing*, *rebuild templates*, *rotate
DCs / MGMT*, or *site.yaml change*. Details and reasons: [docs/decisions.md](docs/decisions.md).

## LAB-261208-00 (compatibility 1.8): templates rebuild themselves on the third Thursday, and shared templates are easier to set up

Needs: nothing (`git pull`). To get the new pre-flight report and runbook step 10,
re-generate the site kit (`./setup/New-LabSiteKit.ps1`). To schedule the rebuild, a host
admin runs `./setup/mgmt/Register-LabTemplateSchedule.ps1` once on the MGMT of the lab
that builds the node's templates (runbook step 10).

Added (issue [GH#37](https://github.com/MidCoast-Labs/midcoast-labs/issues/37)):
- **A scheduled rebuild, on the third Thursday of every month.** Templates were to be
  rebuilt "monthly", and nothing did it. `orchestration/Invoke-LabScheduledTemplateBuild.ps1`
  runs daily from the task `MidCoastLab-TemplateBuild` and builds a family when today is
  on or after this month's third Thursday and the family's current version is older than
  that date. A day the MGMT was off is caught up at its next run; a version built by hand
  on or after the date counts as this month's. It builds the families one after the other
  (one failing doesn't stop the next), commits `instances.yaml` in the site repo and
  pushes it if there is a remote, writes one line per run to
  `C:\ProgramData\MidCoastLab\Logs\Orchestration\template-schedule.log`, and exits
  non-zero when anything failed, so Task Scheduler's "Last Run Result" shows it. It
  refuses on a site that borrows its templates. The third Thursday is always 2 or 9 days
  after Patch Tuesday.
- **`setup/mgmt/Register-LabTemplateSchedule.ps1`** (`-At`, default 02:00; `-Unregister`)
  sets it up: it checks the vault's master password and saves it DPAPI-protected for the
  account that runs the task, in a folder only that account and SYSTEM can read, and
  registers the task to run as that account whether or not anyone is signed in.
  **Security:** anyone who can run as that account, or as an administrator on that MGMT,
  can now read the whole vault. The maintainers accepted this; a template site, whose
  vault holds little, is the better place for the schedule. `Unlock-LabVault` takes
  `-Password` for it.
- **A node template site is the recommended owner of a node's templates**
  (`docs/decisions.md`): an ordinary site that only builds templates, set up once by a
  host admin, never running Phase 1; every lab on the node borrows from it.
  `NEW-SITE.md` and `site.template.yaml` say to ask a host admin for its `vmid_base`.

Changed:
- **`proxmox-setup.sh check` on a site that builds its own templates** now prints other
  labs' templates as warnings while this site has none of its own yet (notes after that).
  A lab with only some families site-neutral is told which family is missing and how to
  fix it (that lab builds it, then this site sets `shared_from`), instead of "Not every
  family, so this site still builds its own". Templates that aren't site-neutral are
  listed too, with family, VMID and owner, as needing a rebuild with 1.7 or later before
  they can be shared.
- **On a site that borrows**, when a family is missing from the `shared_from` lab's range,
  the check now looks at the whole node, names the labs that have site-neutral versions
  (from each template's `vmid_base` description), and prints the exact `shared_from` line
  when one lab has every family. `Test-LabSite.ps1`'s error says to check that
  `templates.shared_from.vmid_base` is the owner's.
- **A site that switched to borrowing cleans up its own old templates.**
  `Remove-LabUnusedTemplates` (run by every rotation) treats this site's own ledger
  versions as superseded when `templates.shared_from` is set: each is deleted, and dropped
  from the ledger, once no instance pins it. Before, they stayed `current` forever, since
  `Build-LabTemplate.ps1` (the only thing that supersedes a version) refuses on a borrower.
  The tag and name checks still apply, and Proxmox still refuses a version with linked
  clones.
- `Build-LabTemplate.ps1`'s help, `docs/architecture.md` and the README: "third Thursday
  of every month, automatically; by hand after critical security updates".

## LAB-261204-04 (compatibility 1.8): a guest session that drops during bootstrap no longer stops a rotation

Needs: nothing (`git pull`). It takes effect on the next run that follows a guest's
bootstrap; a rotation that stopped this way carries on with `-Stage Prepare -Retry`.

Fixed (issue [GH#43](https://github.com/MidCoast-Labs/midcoast-labs/issues/43)):
- **`Invoke-LabMgmtRotation.ps1 -Stage Prepare` stopped with "No valid sessions were
  specified"** while following the new MGMT's bootstrap. `Connect-LabGuest` opens a
  session and then runs two commands in it (the process execution policy, and the MAC
  check); if the guest rebooted or WinRM restarted in between, `Invoke-Command` threw, and
  the error ended the script instead of the next 30-second poll trying again. Those
  commands now run in a `try`: a session that is no longer open counts as "not reachable
  yet", and the caller polls again as it does for a guest that doesn't answer at all.
  The bootstrap on the guest was never affected.
- **A session that dropped during the MAC check was reported as a different machine**
  ("answers, but it's a different machine"). It's now treated as not reachable yet, with
  no warning; a real MAC mismatch still warns as before.

## LAB-261204-03 (compatibility 1.8): a guest's Proxmox name says which lab it belongs to

Needs: nothing (`git pull`). Each machine built from this release gets the new Proxmox
name; existing VMs keep theirs until they are next rotated, and `MGMT-00` keeps its name
until its rotation. **CERT: update to 0.7.1 first** (or together): an older CERT refuses a
VM whose Proxmox name isn't its hostname.

Changed (issue [GH#42](https://github.com/MidCoast-Labs/midcoast-labs/issues/42)):
- **A VM's Proxmox name is now `<hostname>.<site slug>`**, e.g.
  `DC-261204-00.example-lab`. Before, it was just the hostname, so several labs on one
  cluster showed DCs with names of the same form and nothing said which lab each was
  part of. Only the display name changes: the computer name is still `DC-261204-00`.
  Proxmox gives the guest's config drive only the part of the VM name before the first
  dot as its hostname (the rest becomes the FQDN), which is why it's a suffix after a dot
  and not a prefix.
- **The ledger records it**: `New-LabInstance` writes `display_name` on each new instance,
  like `clone_mode`, so changing the site name later never renames (or rebuilds) an
  existing VM. Terraform uses `display_name` when an instance has one and the hostname
  otherwise, so a plan against an existing ledger shows no changes; it refuses a
  `display_name` whose first label isn't the hostname.
- **`Test-LabInventory.ps1`** reports a `display_name` that isn't `<name>.<this site's
  slug>` (`LedgerName`), e.g. a ledger copied from another site.

## LAB-261204-02 (compatibility 1.8): Phase 1 -PlanOnly ends with a summary, and Phase 1 asks before it builds

Needs: nothing (`git pull`); re-generate the site kit (`./setup/New-LabSiteKit.ps1`) for
the new RUNBOOK.md. A Phase 1 run that would create something now waits for an answer:
add `-Yes` to any script or scheduled run that calls it unattended.

Changed (issue [GH#41](https://github.com/MidCoast-Labs/midcoast-labs/issues/41)):
- **`Invoke-LabPhase.ps1 -Phase 1 -PlanOnly` on a new lab ends with its own summary.** It
  used to stop on Terraform's "You didn't use the -out option to save this plan" note,
  which reads like a warning and doesn't say whether the plan was good. It now works as
  on a deployed lab: it lists the changes (`  ...: create`), runs the same safety check an
  apply runs, and ends on `Plan only: nothing was created or kept. N change(s); an apply
  would accept them.` with the command to build. A plan an apply would refuse now fails
  (non-zero exit). Terraform prints "Saved the plan to <temp file>" instead of the note;
  that file is deleted again.
- **`Invoke-LabPhase.ps1 -Phase 1` asks before it applies.** After the plan and the safety
  check, it lists the changes and asks `Plan made at <time>: N change(s), checked as
  safe. Type 'yes' to apply it`. Anything else stops the run (non-zero exit) before
  anything is created; the DCs it allocated stay in the ledger and the next run reuses
  them. A plan with no changes (e.g. `-Retry` once the VMs exist) isn't asked about.
  New switch **`-Yes`** applies without asking. Rotations don't ask.
- The `-PlanOnly` plan isn't saved for a later run to apply: it's made against a
  temporary ledger, Terraform rejects a saved plan once state has changed, and the safety
  check is meant to run just before the apply. The question is asked about the plan that
  is then applied.

## LAB-261204-01 (compatibility 1.8): downloads and module installs retry before giving up

Needs: nothing (`git pull`). It takes effect on the next run of `Install-MgmtTools.ps1`,
the next MGMT bootstrap, Tailscale install and template build; existing machines,
templates and `site.yaml` don't change.

Fixed:
- **One dropped download no longer stops the MGMT toolchain** (issue
  [GH#39](https://github.com/MidCoast-Labs/midcoast-labs/issues/39)). `Install-MgmtTools.ps1`
  stopped at the Git download with `The decryption operation failed` (a TLS stream broken
  partway through), and a MGMT rotation's bootstrap stopped when the PowerShell Gallery
  answered `502 (Bad Gateway)`; in both cases a second run worked. Every network call in
  `platform/roles/mgmt-tools.ps1` now gets **3 attempts, 5 s and then 15 s apart**:
  - every download (PowerShell, Git, Terraform, Packer and their SHA256SUMS, VS Code, the
    VC++ runtime, KeePassXC, the ADK), deleting a partial file before the next try;
  - the release lookups on GitHub and HashiCorp before them;
  - each PowerShell module install (`Install-PSResource`).

  Each retry is logged (`download of Git-….exe failed (attempt 1/3): …; retrying in 5 s`),
  and the last failure says which download or module it was, with the original error.
  An HTTP 4xx (a version pin that doesn't exist, a GitHub rate limit) isn't retried, so it
  still fails at once with the same message.
- **An installer that exits with 1618** ("another installation is in progress", e.g.
  Windows Update on a fresh machine) is run again after the same waits. Every other exit
  code fails as before.
- **The same download retry** in the template build (`Install-LabSoftware.ps1`: the
  PowerShell 7 and Cloudbase-Init MSIs and the release lookup) and in the Tailscale
  install (`Install-LabTailscale`).

## LAB-261204-00 (compatibility 1.8): runbook step 7 shows the borrowing skip before the build commands

Needs: nothing (`git pull`); re-generate the site kit (`./setup/New-LabSiteKit.ps1`) for
the new RUNBOOK.md.

Docs:
- Runbook step 7 is split into pre-flight, templates and Phase 1, so a site that borrows
  templates sees the skip before the build commands (issue
  [GH#40](https://github.com/MidCoast-Labs/midcoast-labs/issues/40)).

## LAB-261202-01 (compatibility 1.8): a template build that can't reach WinRM says why

Needs: nothing (`git pull`). It takes effect on the next template build; existing
templates and `site.yaml` don't change.

Fixed:
- **A build that hangs at "Waiting for WinRM" with no IP address now says why**, in the
  build VM's `C:\Windows\Temp\build-bootstrap.log` (issue
  [GH#36](https://github.com/MidCoast-Labs/midcoast-labs/issues/36)). Packer finds the VM's
  address through the QEMU guest agent, so a build VM that reaches the desktop can still
  leave Packer waiting for 2 hours, with nothing to say which of three causes it is.
  `build-bootstrap.ps1` now checks each:
  - **no network adapter** (the NetKVM driver from the VirtIO ISO wasn't installed): it
    waits up to 3 minutes for one, then stops with a message naming the driver folder;
  - **no DHCP lease on the lab bridge** (the build VM is the only lab VM that relies on the
    router's DHCP; MGMT-00 is static): it waits up to 5 minutes for an address that isn't
    `169.254.*`, then writes a **warning** and carries on, so a late lease still works;
    `ipconfig /all` goes into the log either way;
  - **no guest agent**: the VirtIO guest tools installer's exit code is checked (0 or 3010),
    and the `QEMU-GA` service must exist; it is set to Automatic and started.
  The whole script runs in `try`/`catch`/`finally`, so the log always ends with
  `BUILD BOOTSTRAP FAILED: <reason>` when it stopped early, and the transcript is closed.
- **`Build-LabTemplate.ps1` prints where to look** just before `packer build`: the staging
  VM's ID and node, `ipconfig`, and the bootstrap log, to check before the 2-hour timeout,
  since Packer deletes the VM when it gives up.

## LAB-261202-00 (compatibility 1.8): a rejected Proxmox token says which one, and how to fix it

Needs: nothing (`git pull`). `site.yaml`, the vault's format and the ledger don't change.

Fixed:
- **`Build-LabTemplate.ps1` stopped with a bare `401 (Authentication failed!)`** when the
  Packer token's secret in the vault was wrong (issue
  [GH#36](https://github.com/MidCoast-Labs/midcoast-labs/issues/36)). The pre-flight
  checks only the provisioning token, and nothing said which token failed or where its
  secret lives. The build now checks the Packer token (`GET /version`) right after loading
  it, before deleting unused versions and before Packer, and on failure names the token ID,
  the vault entry, and the command that replaces it.
- **Every Proxmox API 401 names the token** (`Invoke-LabPveApi`): `token '<user>!<name>'
  was rejected (401)`, the vault entry that holds its secret, the line to copy from the
  node's `/root/midcoast-<site>-secrets.txt`, and the `-Replace` command below. Never the
  secret. Other API errors are unchanged. The pre-flight's finding shows the same text.
- **A token secret that isn't a UUID is an error before any API call**
  (`Get-LabPveToken`). Proxmox always generates token secrets as UUIDs, so a pasted
  whole line (`Proxmox token … : <secret>`), a password or a stray space could never work.
- **A rejected token no longer skips the template checks**: `New-LabTemplateVersion`
  still ignores other API errors, but stops on a 401 instead of silently skipping the
  duplicate-name and free-VMID checks.

Added:
- **`Initialize-LabVault.ps1 -Replace <entry>[,<entry>]`** asks again for entries that
  already exist and replaces them: for a token re-created on the node (`proxmox-setup.sh`
  after a teardown makes new secrets, and a plain re-run of `Initialize-LabVault` keeps
  the old ones) or for text pasted wrongly. Only the entries you paste can be replaced
  (the two Proxmox token secrets, the Tailscale auth key, the borrowed templates'
  Administrator password); generated and chosen passwords are refused before the vault is
  opened, since replacing one would lock you out of existing machines. Pasting nothing
  leaves the entry as it was. The end-of-run Tailscale hint now points to it too.

## LAB-261130-06 (compatibility 1.8): a diagnostics report that is safe to post

Needs: nothing (`git pull`). `site.yaml` and the ledger don't change.

Added:
- **`tools/Get-LabDiagnostics.ps1`**, run on MGMT (or a workstation with
  `MIDCOAST_LAB_SITE` set), writes a report to paste into a public issue: versions (release,
  `git describe`, PowerShell, Terraform and its providers, Packer, git, powershell-yaml,
  CERT), `Test-LabInventory` findings, the ledger as roles, slots, sequences and states
  (VMIDs as offsets), and with `-LastRun` or `-Log <file name>` the tail of a run log. The
  site's own values from `site.yaml` become placeholders (`<site>`, `<domain>`,
  `<admin-1>`, `<pve-node>`, …), lab addresses `<subnet>.<host>`, other addresses `<ip>`,
  VMIDs `<vmid+N>`; then any line that matches a secret pattern or the site's `deny.txt` is
  dropped and counted, without showing the line or the pattern. Read-only, and it doesn't
  touch the vault; `-Live` adds `Test-LabSite` findings, which needs the vault.
- **A "Problem report" issue form** (`.github/ISSUE_TEMPLATE/`): release, failing script
  and step, role and slot, what happened, and the report, with a check that the report
  holds nothing private. Security problems are pointed to private reporting.
- **README, "Reporting a problem"**: how to run it, and to describe problems in product
  terms.

Changed:
- **The secret and deny-list patterns live in `Lab.Inventory`** (`Get-LabSecretPattern`,
  `Get-LabDenyPattern`), so `Test-LabPublicTree.ps1` (the pre-push hook and CI) and the
  report use the same rules. The hook finds the same things as before.

## LAB-261130-05 (compatibility 1.8): -PlanOnly plans a deployed lab

Needs: nothing (`git pull`). `site.yaml` and the ledger don't change.

Changed:
- **`Invoke-LabPhase.ps1 -Phase 1 -PlanOnly` now plans on a deployed lab.** When every DC
  is already active it used to print "Phase 1 is already deployed" and stop without
  running Terraform, so there was no supported way to check that Terraform still agrees
  with the lab after taking a release. It now runs `terraform plan` against the real
  ledger, read-only (the ledger isn't saved and no plan or state is kept), and prints
  *No changes: Terraform agrees with the lab.*, or lists each change. If an apply would
  refuse the plan (the same check Phase 1's apply runs: any delete, or an update that
  drops a disk from an active machine), the run fails with a non-zero exit. An empty or
  partly built lab plans as before, and `-Retry` without `-PlanOnly` is unchanged.
- **Taking a release** (README, step 4, and the clone instructions): after
  `Test-LabInventory.ps1`, run `./orchestration/Invoke-LabPhase.ps1 -Phase 1 -PlanOnly`;
  it should say *No changes*. If it lists changes or fails, don't apply.

## LAB-261130-04 (compatibility 1.8): Terraform's state path is set through the local backend

Needs: nothing (`git pull`; the next run's `init` configures the local backend at the same
state file). If that `init` stops instead ("Backend configuration changed", or a migration
offer because a stray `terraform/terraform.tfstate` exists), check `terraform.state.path`,
move any stray `terraform/terraform.tfstate` aside, and run once in `terraform/`:
`terraform init -reconfigure -backend-config=path=<terraform.state.path>`. The error from
`Invoke-LabTerraform` says the same.

Fixed:
- **Every Terraform plan and apply warned `Deprecated flag: -state`** (issue #29).
  `Invoke-LabTerraform` passed `-state=<terraform.state.path>` to `plan`, `apply` and
  `output` because `terraform/` had no backend block, and a later Terraform release may
  drop the flag. `terraform/versions.tf` now has an empty `backend "local" {}`, and
  `Invoke-LabTerraform` passes the inventory path at `init` (`-backend-config=path=…`)
  instead of `-state`. The state stays where it was, outside the repo, and its path still
  comes from inventory.

Changed:
- **`init` doesn't reconfigure the backend by itself.** If `terraform.state.path` changes,
  `init` stops instead of pointing at a new, empty state file; see
  [docs/decisions.md](docs/decisions.md).

## LAB-261130-03 (compatibility 1.8): DC rotation's first check after the FSMO move no longer looks like a failure

Needs: nothing (`git pull`; the next `Invoke-LabDcRotation.ps1 -Stage Add` uses it).

Changed:
- **`Invoke-LabDcRotation.ps1 -Stage Add` shows its first validation after the FSMO move
  as a probe** (issue #30). Right after the move, the DCs are often still locating the
  old PDC emulator, so AD-003, FSMO-001, TIME-001 and LAPS-002 fail until DNS and the DC
  locator settle. Those findings used to be printed in red as CRITICAL/HIGH before the
  script said it expected them to settle, which read as if the rotation had broken
  something. Now, if the first check isn't clean, it prints one grey line per DC
  (`<computer> [<role>]: <status>, <n> finding(s)`), settles for 5 minutes as before and
  checks again; the second check, in full and in its normal colours, is the verdict. If
  the second check still isn't clean, the first check's findings are printed in full
  after it, for comparison. A clean first check is the verdict, as before; any status
  other than `Passed` (including `PassedWithWarnings`) still triggers the settle. The
  pre-flight and Retire health checks print and decide exactly as before.

## LAB-261130-02 (compatibility 1.8): inventory validation requires MGMT's PowerShell version

Needs: nothing (`git pull`). The shipped `lab.yaml` already has the key, and `site.yaml`
doesn't change.

Changed:
- **`Test-LabInventory` now requires MGMT `software_versions.powershell`**, like the other
  MGMT tool versions (issue [GH#35](https://github.com/MidCoast-Labs/midcoast-labs/issues/35)).
  A `lab.yaml` that has MGMT `software_versions` without `powershell` (for example a copy
  edited before LAB-261130-01) now fails with `MGMT is missing
  software_versions.powershell.`; add `powershell: latest`, or pin a version that has a
  win-x64 MSI.

## LAB-261130-01 (compatibility 1.8): the MGMT toolchain picks an installable PowerShell

Needs: nothing (`git pull`; the next MGMT toolchain install uses it). An MGMT that
already has PowerShell 7 isn't changed (issue #35).

Fixed:
- **`Install-MgmtTools.ps1` stopped at its first step** with `No asset matching
  '^PowerShell-[\d\.]+-win-x64\.msi$' in PowerShell/PowerShell v7.7.0`, and so did the
  bootstrap of a pipeline-built MGMT, which runs the same `platform/roles/mgmt-tools.ps1`.
  It asked for GitHub's latest PowerShell release, and 7.7.0 has no Windows x64 MSI.
  LAB-261126-01 fixed this for template builds only. The MGMT toolchain now picks
  PowerShell the way template builds do: `latest` is the highest stable version that
  has a win-x64 MSI (7.6.10 today; a 7.7.x with an MSI is picked up when it appears),
  each newer release it skips is logged, and the MSI's SHA-256 is checked against the
  digest GitHub publishes.

Changed:
- **MGMT `software_versions` has a `powershell` key** in `lab.yaml` (`latest`). A pinned
  version, e.g. `7.6.10`, must have a win-x64 MSI, or the install stops and says so. A
  `-Versions` without `powershell` means `latest`, as before.

## LAB-261130-00 (compatibility 1.8): the product repo stands on its own

Needs:
- If you have a local untracked `terraform/.terraform.lock.hcl`, delete it before
  merging.
- Old-layout sites whose ledger was modified will get a modify/delete conflict on
  `inventory/instances.yaml`. Keep yours (`git add inventory/instances.yaml`), or move
  the ledger to `site/` (LAB-261128-00).

This is the first release made directly in this repo rather than exported into it.

Added:
- **`terraform/.terraform.lock.hcl`**: the provider lock, bpg/proxmox 0.120.0, with
  hashes for windows_amd64 (MGMT) and linux_amd64. `versions.tf` still allows `~> 0.95`;
  the lock is what fixes the version. `terraform init` uses it as it is, and
  `terraform init -upgrade` moves to a newer version deliberately.
- **CI, `.github/workflows/public-tree.yml`**: runs `tools/Test-LabPublicTree.ps1` on the
  whole tree (forbidden paths, secrets, `docs/scripts.md` current; no deny list) on every
  PR and every push to `master`. It doesn't replace the pre-push hook
  (`tools/Install-LabGitHooks.ps1`): by the time CI runs, the commits are public.

Changed:
- **`inventory/instances.yaml` is no longer in the product.** A site's ledger lives in
  its site folder. The path is gitignored, and `Test-LabPublicTree` refuses it outright,
  even empty. An old-layout site keeps its own tracked copy, and `Initialize-LabRepo.ps1`
  still creates one for a new old-layout site.

Removed:
- **`tools/Export-LabRelease.ps1`**: releases are no longer exported into this repo
  from a private copy. Older sections that mention it are history.

## LAB-261128-02 (compatibility 1.8): an ISO name with a space fails validation and pre-flight

Needs: nothing for a lab that's already set up. For a site still being set up,
regenerate the site kit (`./setup/New-LabSiteKit.ps1`) and run the new
`proxmox-setup.sh` (issue #33).

Fixed:
- **An `isos:` value with a space passed `proxmox-setup.sh` pre-flight**, e.g.
  `local:iso/CLIENT_EVAL x64.iso`. Pre-flight split it into two names, neither matched
  the MGMT-00 ISO, so a missing MGMT-00 ISO was only a warning; setup then created the
  pool, role, user, tokens and ACLs and failed at `qm create`, part-way done.

Changed:
- **`Test-LabInventory.ps1` rejects whitespace in an `isos:` value** (`IsoName`, an
  error naming the setting and the value), so `New-LabSiteKit.ps1` refuses to generate
  a kit for it. A Proxmox volume name can't usefully contain a space: rename the file.
- **Pre-flight checks the Windows 11 and VirtIO ISOs by their own values** (`MGMT00_ISO`,
  `VIRTIO_ISO`), not by matching items of the space-separated `ISO_FILES`. A missing one
  fails pre-flight, before anything is created, whatever `ISO_FILES` holds, when MGMT-00
  is to be created. Otherwise (MGMT-00 exists, or `CREATE_MGMT00=0`) and for template-only
  ISOs, a missing ISO is still a warning.

## LAB-261128-01 (compatibility 1.8): a re-run of proxmox-setup.sh accepts its own user

Needs: nothing for a lab that's already set up. For a site still being set up,
regenerate the site kit (`./setup/New-LabSiteKit.ps1`) and run the new
`proxmox-setup.sh` (issue #32).

Fixed:
- **Re-running `proxmox-setup.sh` failed pre-flight on the service account its first run
  created**: `user '…' belongs to site '<site>.', not '<site>'`, with a trailing full
  stop. The user's comment has a full stop straight after the site name, and pre-flight
  read that full stop as part of the name, so a setup that stopped part-way couldn't be
  resumed.

Changed:
- **The pool's and the user's comments are defined once** (`POOL_COMMENT`,
  `USER_COMMENT`), used when setup creates them and compared in pre-flight. A comment
  that is exactly this site's means this site's object; otherwise the owner is read from
  the full comment format, then from the looser pattern used before, so a pool or user
  that names another site still stops pre-flight. Site names that contain or end in a dot
  (which `site.name` allows) are handled. Existing pools and users need no change: their
  comments already have this form.

A kit generated before this release keeps the bug until it is regenerated. To fix one
in place, in the kit's `proxmox-setup.sh`:
`sed -i "/re.search(r'site (/s/print(m.group(1) if m else '')/print(m.group(1).rstrip('.') if m else '')/" proxmox-setup.sh`
(right for site names that don't end in a dot).

## LAB-261128-00 (compatibility 1.8): the site folder

Needs: nothing. The old layout (`inventory/site.yaml`, `inventory/instances.yaml`) still
works, with a warning; move both into `site/` when convenient (below).

Changed:
- **A site's files live in the site folder, `site/`**: `site.yaml`, the ledger
  `instances.yaml` and, optionally, `deny.txt`. The product's `.gitignore` lists `site/`
  (and `inventory/site.yaml`, so a new one can't be committed by mistake), and the folder
  is a git repository of its own: the ledger is committed there
  (`git -C site add instances.yaml; git -C site commit`), and the pipeline's commit hint
  says so. On a workstation the folder can be elsewhere: set `MIDCOAST_LAB_SITE` to it.
  On MGMT only `site\` is accepted. Why: [docs/decisions.md](docs/decisions.md), "The
  site folder".
- **Every script finds the site the same way** (`Get-LabSiteDirectory` and
  `Get-LabSiteFile` in Lab.Inventory): the orchestration, `Test-LabInventory.ps1`,
  `New-LabSiteKit.ps1`, `Initialize-LabVault.ps1`, `Reset-LabLedger.ps1` (commits the
  ledger in the site's repo) and the MGMT rotation (also warns about uncommitted changes
  in the site's repo).
- **Terraform is given the ledger and the resolved inventory** on every plan and apply
  (`-var=ledger_path`, `-var=inventory_path`); before, apply read `variables.tf`'s
  default ledger path. Its default is now `../site/instances.yaml`.
- **The MGMT handover checks the site arrived**: the ledger where the site keeps it, and
  `site\.git` when the old MGMT's site folder is a repository.
- **`Initialize-LabRepo.ps1`** takes `site\site.yaml` (or the old layout, with a
  warning), makes `site\` a git repository and commits it, starts an empty ledger there
  if there is none, and refuses if the product repo tracks `site\` or, in the new layout,
  `inventory\site.yaml`.

Added:
- **`tools/Test-LabPublicTree.ps1`**: refuses site files (`site/`, `inventory/site.yaml`,
  a ledger that isn't empty), vaults, Terraform state, passwords files, secret-shaped lines
  and, with a deny list, a site's private patterns; on a whole tree, or on just the commits
  being pushed. It also checks `docs/scripts.md` is current.
- **`tools/Install-LabGitHooks.ps1`**: installs a pre-push hook that runs it on every
  push, with `site/deny.txt` (or `deny.txt` in `MIDCOAST_LAB_SITE`). **Run it in every
  clone you push from:** once a branch is on GitHub it is public, and the hook is the only
  check that runs before that.

To move an existing lab to the site folder, on MGMT, in `C:\MidCoastLab\repo`, after a
pipeline run with the ledger committed:
```powershell
New-Item site -ItemType Directory
Move-Item inventory/site.yaml, inventory/instances.yaml site/
git rm --cached inventory/site.yaml inventory/instances.yaml   # skip if they weren't tracked
git commit -m "Site files moved to the site folder"
git -C site init; git -C site add -A; git -C site commit -m "Site"
./orchestration/Test-LabInventory.ps1
```
After that, push the site's repo (`git -C site push`) to a **private** remote of its own.

## LAB-261127-03 (compatibility 1.8): the repos' new home, MidCoast-Labs

Needs: nothing. Documentation only; no script changes (issue #31).

Changed:
- **The public repos moved to the GitHub organization
  [MidCoast-Labs](https://github.com/MidCoast-Labs)**, from a personal account. The
  README's Releases links and `git clone` URL point there, and `LICENSE` names
  MidCoast-Labs as the copyright holder.

Existing clones keep working through GitHub's redirect. To point one at the new home:
`git remote set-url origin https://github.com/MidCoast-Labs/midcoast-labs.git`. Release
tags are unchanged.

## LAB-261127-02 (compatibility 1.8): MGMT rotation keeps CERT and the logs

Needs: nothing. The next MGMT rotation (`Invoke-LabMgmtRotation.ps1 -Stage Prepare`)
does it (issue #29).

Fixed:
- **A MGMT rotation lost CERT, its run history and the pipeline's logs.** The handover
  copied only the repo, the Terraform state and the vault; Complete then destroyed the
  rest with the old VM.

Changed:
- **The handover reinstalls CERT on the new MGMT** by copying the old MGMT's CERT folder
  (`lab.yaml` `handover.cert_path`, `C:\MidCoastLab\cert`) as it is: `.git`,
  `cert.config.yaml`, module sources and module state, so the same version, config and
  modules. Its runs folder (`runs_path` in CERT's config, by default
  `C:\MidCoastLab\cert-runs`) comes too, to the same path. Each run folder keeps its own
  ACL (the account that ran CERT, and SYSTEM): the handover records it, puts it back after
  locking down `C:\MidCoastLab`, and checks nothing in it grants the Tier 0 group. With no
  CERT installed it prints `CERT: not installed, nothing to copy`.
- **The handover copies the pipeline's logs** (`handover.logs_path`,
  `C:\ProgramData\MidCoastLab\Logs`, this Prepare's own transcript included) to
  `Logs\Previous\<old MGMT>` on the new MGMT, so they don't overwrite its own; logs the
  old MGMT inherited from earlier rotations go to `Previous\` as they are. They follow the
  usual 90-day retention.
- **A failed CERT or log copy stops the handover**, like any other handover copy: partial
  copies are removed, the ledger restored and the old MGMT stays active. That includes a
  CERT run folder the account running Prepare can't read: run Prepare as the account that
  ran CERT.
- Folders now go over as one zip each (the repo too), staged with files opened for shared
  reading so open logs can be copied, and checked by file count after extraction.
  Abort's cleanup removes everything the handover wrote.
- `lab.yaml` `handover` has two new keys, `cert_path` and `logs_path`;
  `Test-LabInventory` requires them.

## LAB-261127-01 (compatibility 1.8): DNS clients use every DC slot

Needs: one line on an existing MGMT (below), or nothing until its next rotation. DCs need
nothing: each DC rotation puts them on the new lists (issue #27).

Fixed:
- **A DC rotation left MGMT with a retired DC as a DNS server.** The rotation repointed
  every DNS client at the active DCs, but MGMT itself, the machine running it, only from an
  elevated window; otherwise it printed "Not elevated: set this machine's DNS servers
  yourself" and MGMT kept one dead and one live DNS server after Retire.

Changed:
- **DNS clients come from the DC slots, not from which DCs are active**, so they never
  change and a rotation has no DNS client to repoint:
  - machines that aren't DCs (MGMT, later member roles): all three DC slot addresses, in
    slot order (A, B, C): in the build metadata of a pipeline-built MGMT, and from
    `setup/mgmt/Join-LabDomain.ps1` for the hand-built one;
  - DCs: the other two slots, then loopback (partners first, loopback last, as `DNS-004`
    checks): after promotion, in Phase 1's final step and at each rotation.
  One slot is empty outside a rotation. Windows moves past a server that doesn't answer
  after about a second and prefers the one that did, so it costs an occasional slow
  lookup, not failures.
- **`Invoke-LabDcRotation.ps1` needn't be elevated any more**: it changes no machine but
  the DCs' own DNS lists (and on DCs built from this release, not even those). It no longer repoints other lab
  machines or this MGMT.
- **`MGMT-005`** checks WinRM/HTTPS to every DC slot and passes when at least two answer
  (the DC role's instance count), naming the slot that doesn't.

To do by hand, on an existing MGMT, in an **elevated** PowerShell 7 window (`.10`–`.12`
on your lab subnet are the three DC slots):

```powershell
$i = (Get-NetRoute -DestinationPrefix '0.0.0.0/0' | Sort-Object RouteMetric | Select-Object -First 1).ifIndex
Set-DnsClientServerAddress -InterfaceIndex $i -ServerAddresses <subnet>.10,<subnet>.11,<subnet>.12
```

## LAB-261127-00 (compatibility 1.8): Tailscale on MGMT only

Needs: rotate DCs (nothing at once: each DC built from this release has no Tailscale, and
each rotation retires one that has it, logging it out of the tailnet cleanly). MGMT is
unchanged. No `site.yaml` change: `tailscale.enabled` still switches it for the whole site
(issue #26).

Changed:
- **DCs no longer join the tailnet.** Tailscale on a DC was mostly work to keep a second
  adapter out of AD's DNS, and left a reusable auth key on every DC. `lab.yaml` now says
  per role who joins: `tailscale: true` on MGMT, `tailscale: false` on DC; a role without
  the value doesn't join (roles added later opt in the same way). A DC gets no auth key in
  its build secrets, no install, no AuthKey policy and no watchdog; `TS-001` passes on it
  as "not used by this role". `Test-LabInventory` checks the value is true or false.
- **Getting to a DC**: Tailscale to MGMT, then Remote Desktop from MGMT (DCs already allow
  it from the lab subnet), or the Proxmox console.
- The DNS safeguards stay for now (`Set-LabDcSingleHomed`, the rotation's Tailscale
  record cleanup, `DNS-005`): harmless with one adapter, and they still catch leftovers
  from DCs built before this release. A later release can remove them.

Fixed:
- **Retiring a DC left its device on the tailnet.** The rotation demotes first, and until
  the restart after the demotion the machine accepts neither the domain accounts nor the
  new local Administrator password, so the logout was refused ("couldn't reach ... remove
  it in the Tailscale admin console"). Retire (and Abort, for the replacement) now logs
  the DC out before demoting it, while the domain credentials still work; the AuthKey
  policy and watchdog are removed first, so it doesn't log back in.

To do by hand: remove the devices earlier retirements left behind in the Tailscale admin
console.

## LAB-261126-01 (compatibility 1.7): template builds pick an installable PowerShell

Needs: nothing (`git pull`; the next template build uses it).

Fixed:
- **Template builds failed at "Install-LabSoftware.ps1"** with a GitHub 404 page, after
  half an hour of updates. PowerShell 7.7.0, GitHub's latest release, has no Windows x64
  MSI. `software_versions.powershell: latest` is now the highest stable version that has
  one (7.6.10 today; a 7.7.x with an MSI is picked up when it appears), and a pinned
  version without one is an error that says so. The MSI's SHA-256 is checked against the
  digest GitHub publishes.
- **`Build-LabTemplate.ps1` checks this before starting Packer**, and names the version
  the template will get. If GitHub can't be reached from MGMT it warns and goes on.

## LAB-261126-00 (compatibility 1.7): share templates between labs on one node

Needs: nothing for a lab that keeps building its own templates (`git pull`; its next
monthly template build is site-neutral). To lend templates to another lab, the owner
rebuilds both once with this release. To borrow, a new site sets
`templates.shared_from` (issue #25).

Added:
- **Site-neutral templates.** The template no longer carries its lab's MGMT addresses:
  it carries the MGMT slots' host numbers, and each clone puts them in the subnet of the
  DHCP address it gets on first boot. Versions built from this release are tagged
  `site-neutral` and say which lab built them. Requirement: the lab bridge's DHCP scope is
  inside the lab subnet. New versions have no NIC (Proxmox checks the source's bridge when
  cloning); Terraform adds each clone's NIC on its own lab's bridge, as before.
- **`site.yaml templates.shared_from.vmid_base`** (optional): clone another lab's
  templates instead of building your own. The current version per family is the owner's
  newest site-neutral one on the node. `proxmox-setup.sh` grants clone and read rights on
  the owner's template VMIDs (role `MidCoastTemplateUser`), and takes back grants outside
  the current range; borrowed pins record `template_owner`, so a site can stop borrowing
  or switch owners and rotate its machines over; `Build-LabTemplate.ps1`
  refuses on a borrowing site; the vault keeps the owner's local Administrator password
  (`MidCoast-TemplateAdministrator`, asked for by `Initialize-LabVault.ps1`), and each new
  machine gets this site's own password on first connection.
- **Templates are checked before a new lab is deployed.** `proxmox-setup.sh check`
  requires a borrowing site's templates to exist (site-neutral, on its template
  storage), and on a building site lists other labs' site-neutral templates on the node
  with the `shared_from` line that would use them. `Test-LabSite.ps1` does the same with
  the lab's token: errors when borrowed templates are missing or out of reach, a warning
  when a building site has none yet.
- **Owners keep templates other labs use.** `proxmox-teardown.sh` keeps templates that
  another lab's VMs are linked clones of, with the pool holding them, and lists the VMs;
  `Remove-LabUnusedTemplates` says another lab may be why a version can't be deleted.

Not included: issue #25's template-only "factory" site (part C).

## LAB-261123-01 (compatibility 1.6): get a release

Needs: nothing.

Docs: the README and the runbook point to the latest release on GitHub for a tested
version (`master` can be ahead of it): its zip, or a clone with a branch of your own at
the release's tag, so the ledger's commits have a branch to go on.

## LAB-261123-00 (compatibility 1.6): REPL-001 reads each link's own state

Needs: nothing (`git pull`). Existing DCs get the new check at their next rotation.

Fixed:
- `REPL-001` (no replication failures) reads each inbound link's failure count from
  `repadmin /showrepl /csv`, for every naming context, the DNS application partitions
  included. It used `Get-ADReplicationFailure`, which reads the KCC's in-memory failure
  cache. A successful replication doesn't clear that cache, so a DC rolled back to a
  snapshot that includes RAM (as CERT takes them) kept failing `REPL-001`, and CERT's
  pre-flight refused to start, for a failure from before the snapshot. Restarting
  Active Directory Domain Services on the DC clears the old cache.

## LAB-261122-00 (compatibility 1.6): ignore password notes

Needs: nothing (`git pull`).

Fixed:
- `.gitignore` covers `passwords` and `passwords.*`. `Initialize-LabRepo.ps1` commits
  everything in the folder that isn't ignored, so a note of the secrets that
  `proxmox-setup.sh` prints, saved beside the repo's files, went into git. Other file
  names are still committed: keep such notes outside the folder. A file that is already
  tracked stays tracked until `git rm --cached <file>`.

## LAB-261121-00 (compatibility 1.6): several labs per cluster, CERT, fixes from the v1.5 build

Needs: **re-run the site kit's `proxmox-setup.sh`** on the node (role update only: it adds
two privileges to the provisioning role and a site comment to the user; nothing is
recreated), then `git pull`. No `site.yaml` change: a site built before 1.6 keeps its
Proxmox names. Minor version because the templates' tag and the lab's names on the
cluster are now inventory values, and a new optional `site.yaml` setting exists.
Closes #19, #20, #21, #22, #23, #24.

**Public repo clean-up.** `inventory/site.yaml` (a real site's), `.obsidian/` and
`Untitled.base` were committed to `master` on 2026-11-06 by mistake and are removed;
editor clutter is gitignored. If your clone predates this release, `git pull` removes
them. They are also rewritten out of the history of the public repo, so a clone made
before this release needs `git fetch` and a reset onto the new `master` rather than a
plain pull.

Added:
- **Several labs on one cluster** (#24). The pool, provisioning role, VM tag and
  provisioning user are inventory values: `lab.yaml` keeps the pre-1.6 names
  (`MidCoast-Lab`, `MidCoastProvisioner`, `midcoast-lab`, `terraform-prov@pve`) as
  defaults, and `site.yaml` may set `proxmox.pool`, `proxmox.role`, `proxmox.tag` and
  `proxmox.service_account.user`, with `{site}` standing for the site slug (`site.name`,
  lower case, `[a-z0-9-]`). `site.template.yaml` and `site.example.yaml` ship
  `MidCoast-Lab-{site}` and friends, so every new site gets its own names. Each lab still
  needs its own network segment and VMID block. `proxmox-setup.sh check` and
  `Test-LabSite.ps1` refuse a pool or user another site created (its comment names the
  site) and report a VM of another lab inside this block as an overlapping VMID block;
  every ownership check uses the site's tag. `proxmox-teardown.sh` takes
  `--pool --user --role --tag` (the runbook's "Starting over" prints them for your site).
  Validation checks the resolved names against what Proxmox accepts. NEW-SITE.md,
  decisions.md and architecture.md no longer say "one lab per cluster".
- **Snapshots for CERT** (#23). The provisioning role gains `VM.Snapshot` and
  `VM.Snapshot.Rollback`, so CERT (the break/fix scenario runner) can snapshot and roll
  back the lab's VMs with the lab's own token. While a CERT scenario is active
  (`C:\MidCoastLab\CERT.lock`, `handover.cert_lock_path` in `lab.yaml`), `Invoke-LabPhase`,
  both rotations, `Build-LabTemplate` and every Terraform apply refuse to run, the same
  way they do for `HANDOVER.lock`: a rotation inside a scenario would be undone by the
  rollback and leave the ledger describing machines that no longer exist.
- **`orchestration/Reset-LabLedger.ps1`** (#20). After `proxmox-teardown.sh`, the ledger
  in the repo and the Terraform state still describe the old lab, and Phase 1 said
  *already deployed*. The script empties `instances:`, drops template versions that are
  gone from Proxmox, removes the Terraform state and the lock files, and commits. It
  refuses while any listed VM still exists, so it can't reset a live lab. `Test-LabSite`
  now reports an active instance or current template that is missing from Proxmox as an
  error pointing at it; `Invoke-LabPhase -Phase 1` checks the active DCs exist before
  saying "already deployed"; the teardown prints the reminder; runbook "Starting over"
  has the step.

Changed:
- **`Initialize-LabVault.ps1`** (#19): the password rules are printed before the prompt;
  a wrong master password is asked again (three tries) and nothing is written until the
  vault really opens (before, every `Set-Secret` "succeeded" against a locked vault and
  stored nothing); the passwords of your own `<username>` and `<username>-a` accounts can
  be chosen (12+ characters, three classes) or generated, asked once per run;
  `-GeneratePasswords` skips the question. A database created in the same run is
  unlocked with the password you just chose, not asked again.
- **git `core.filemode=false`** on the repo (#22): set by `Initialize-LabRepo.ps1` and by
  the MGMT handover (`Set-LabGitRepoConfig` in `Lab.System`), since a clone copied from
  Linux keeps `core.filemode=true` and every `.sh` file then shows as modified on Windows
  and blocks merges. `Test-LabSite.ps1` warns when it's still true.
- Runbook (#21): step 4 says to wait for Windows Update to finish before the toolchain,
  with a PowerShell check for "still installing / restart pending"; step 5 says to wait
  for the RSAT lines before moving on.

Docs: `docs/scripts.md` regenerated (new script and parameters).

## LAB-261105-04 (compatibility 1.5): MGMT-00 by script, scripts reference

Needs: nothing for a running lab (`git pull`); the next DC or MGMT rotation carries the
shared role code, and no template rebuild or `site.yaml` change is needed. Minor version
because how MGMT-00 is built changed (an optional tailnet join during its install) and the
first-build steps are now scripts. Closes issues #3–#17.

Runbook (`docs/runbook.md`, was `docs/mgmt-00.md`, #17), now paste-and-run on MGMT-00:
- **Step 5** names the folder first and uses two scripts (#5, #6, #7, #11):
  `Install-MgmtTools.ps1` (elevated; `Set-ExecutionPolicy ... -Force`, so no prompt) then
  new **`Initialize-LabRepo.ps1`**, which copies the repo to `C:\MidCoastLab\repo`, makes it a
  git repository when it isn't one (no remote needed), sets the git identity and validates.
  `Install-MgmtTools` ends by naming the next command.
- **Git identity comes from `site.yaml`** (#13): `Set-LabGitIdentity` derives name and
  e-mail from your administrator entry (`<username>@<tenant domain>`), on every account
  and every MGMT; `Initialize-LabVault` and MGMT rotation `Complete` apply it. The
  `git config --global` lines are gone from every guide.
- **Step 6**: `Initialize-LabVault.ps1` creates the `.kdbx` itself with `keepassxc-cli`
  (#8); the vault no longer has to be made in the GUI first.
- **Step 8 is one script** (#12, #15): new **`Join-LabDomain.ps1`** points DNS at the
  active DCs, joins the domain with `svc-domainjoin`, schedules the post-join rules
  (Remote Desktop for the Tier 0 group, git `safe.directory`, the `C:\MidCoastLab` ACL) as a
  one-shot SYSTEM task for the next start-up, and restarts. The "register the vault"
  step is a code block.
- **Step 9 and `Invoke-LabMgmtRotation -Stage Prepare` say the same thing** (#14):
  `Complete -KeepOld` first, `Complete` to destroy. The guides and every script's closing
  "commit the ledger" line use one wording (`Write-LabCommitHint`).
- **Step 7 spells out `-Template windows_server_2022`** (#10); `Build-LabTemplate -Template`
  is validated against `lab.yaml`'s template keys instead of a fixed list, and every
  "build it first" message names the right key (`Get-LabTemplateKey`).
- **"Starting over"** (the teardown commands, with your VMID block filled in) moved from
  the README to the end of the runbook (#3).

Added:
- **MGMT-00 on the tailnet during its install** (#4): with `tailscale.enabled`,
  `proxmox-setup.sh` asks for a **one-time** auth key (or takes `TAILSCALE_AUTHKEY`),
  puts it on the root-only answer CD, and MGMT-00 joins at first logon; the CD is shredded
  afterwards and the key never enters the site kit. Step 6 (`Join-LabTailnet.ps1`) then
  switches it to the vault's reusable key with the policy and watchdog. Enter nothing to
  skip.
- **`docs/scripts.md`** (#16): every script, its parameters and switches, where it runs,
  generated from the scripts' own help by `tools/New-LabScriptReference.ps1`;
  `Export-LabRelease` refuses to export while it's stale (`-Check`).
- **A locked vault asks for its password** (#9) instead of failing: `Get-LabSecretText`
  prompts once per run. Every guide says so; `Unlock-SecretVault` is optional.

Changed, code (one implementation each, shared by the hand-build and the pipeline):
- `Lab.System`: `Enable-LabRemoteDesktop`, `Test-LabRemoteDesktop`,
  `Grant-LabRemoteDesktopGroup`, `Set-LabMgmtFolderAcl`, `Add-LabGitSafeDirectory`,
  `Join-LabTailnet` replace the copies in `dc.ps1`, `mgmt.ps1`, the validations and the
  handover. `Lab.Validation`: `Invoke-LabCommonChecks` (NET, TS, MEM, EVAL) replaces the
  copies in both validation scripts. Behaviour is unchanged.
- `Build-LabTemplate` uses `Get-LabPveToken -Purpose packer`; the handover zip path comes
  from inventory; an unused variable and a stray section in `Invoke-LabPhase` and
  `Test-LabInventory` are gone; the Packer scripts have comment-based help; the catalog's
  recovery notes name the current rotation commands.

## LAB-261105-03 (compatibility 1.4): README and NEW-SITE reorganised

Needs: nothing (`git pull`). Documentation only; no script changes.

- `README.md` is now read first, act last: what the lab is, how the documents fit
  together, **a lab's lifecycle** (prepare, first build, run, update, start over; this
  replaces "Status", "What Phase 1 does" and "Keeping in step"), requirements and reference
  sections, then one **checklist** at the end: get the repo (clone or download), unblock
  it, install `powershell-yaml`, fill in `site.yaml`, check it, generate the site kit, and
  follow `RUNBOOK.md`. Git is needed only on MGMT, not on your workstation.
- `docs/NEW-SITE.md` is now only what to collect for `site.yaml`, where to find each
  value, how to fill it in, and what the checks' complaints mean. The Git setup, the site
  kit and the runbook summary moved to the README checklist and the runbook.
- New `docs/replace-mgmt.md` and `docs/replace-dc.md`, moved from the README's "Replacing
  MGMT" and "Replacing a DC" (with `git push` after each ledger commit).
- `docs/mgmt-00.md` and `inventory/site.template.yaml` point to the new places.

## LAB-261105-02 (compatibility 1.4): tear a site down

Needs: nothing (`git pull`).

- `setup/proxmox/proxmox-teardown.sh`: removes a site from Proxmox so it can be built again
  from scratch, keeping the ISOs. Shows the plan first (`--dry-run` stops there) and asks
  you to type DESTROY. It removes only the lab's own VMs in its VMID block (tagged
  `midcoast-lab`, or in the pool; anything else there is listed and skipped), clones
  before templates, leftover disks in that block, the pool, the provisioning user and its
  tokens, the role, MGMT-00's answer CD and any leftover secrets file; with
  `--include-backups`, the block's vzdump backups.

## LAB-261105-01 (compatibility 1.4): ready to publish

Needs: nothing (`git pull`).

- MIT licence (`LICENSE`) and `SECURITY.md`.
- `inventory/site.example.yaml`: the filled-in example site (`example.com`), separate from
  your own `site.yaml`. The public repo ships no `site.yaml`, so pulling a release never
  touches yours.
- `tools/Export-LabRelease.ps1`: exports a release (no `site.yaml`, an empty ledger, no
  Terraform lock file) for the public repo, and refuses if anything in it matches this
  site's private patterns (`tools/release-deny.txt`, never exported) or looks like a secret.
- README: what the lab is (and isn't), how to get it, licence. NEW-SITE: starting from a
  clone, keeping the public repo as `upstream`, and pulling releases.

## LAB-261105-00 (compatibility 1.4): release names

Needs: nothing (`git pull`).

The first release under release names. Everything in v1.4 below, as built and run on the
first real site (two DCs, a pipeline-built MGMT, Tailscale), plus:
- `lab.yaml` has `release:`. Machines record it in their metadata (`platform_version`, e.g.
  `LAB-261105-00 (7598827)`), templates in their Proxmox description.
- `Test-LabInventory` checks the release name's format.

## v1.4 (Nov 2026, before release names): fixes from the first real build

Everything found while building the first real site end to end. No site has to change
`site.yaml`, so this is a minor version; set the lab's DHCP server to authoritative.

Added:
- **Tailscale on every lab machine** (optional: `site.yaml` `tailscale.enabled: true`; the
  auth key in the vault as `MidCoast-Tailscale-AuthKey`, asked for by Initialize-LabVault).
  DCs and MGMT join at the end of their setup with `--unattended --accept-routes=false
  --accept-dns=false`; the Tailscale adapter never registers in DNS; Remote Desktop is
  allowed on that adapter only. DCs first limit the DNS records they publish and Netlogon to the lab
  address and register the domain and gc A records for it themselves, so no Tailscale
  address reaches AD's DNS (`DNS-005`). MGMT-00 joins with `setup/mgmt/Join-LabTailnet.ps1`.
  Retiring a DC or MGMT logs it out of the tailnet first. A failed join is a warning
  (`TS-001`), never a failed build. Optional, so still a minor version. The key must be
  reusable, tagged and not ephemeral; every guide and the vault prompt say so. Each
  machine also gets Tailscale's system policies (AuthKey, unattended, no DNS, no routes,
  readable by SYSTEM and Administrators only), because a CLI login didn't survive a
  restart on the first DCs. And a watchdog (scheduled task `MidCoastLab-Tailscale`, at
  start-up and every 15 minutes) logs a machine back in whenever updates or restarts have
  logged it out; `platform/tailscale/Enable-LabTailscaleWatchdog.ps1` adds it to existing
  machines.
- **MGMT-00 installs unattended.** `proxmox-setup.sh` builds an answer CD on the node and
  starts the install: disk and VirtIO drivers, no first-run screens (licence, privacy,
  account), a local admin `LabAdmin` with a generated password, then guest tools, name,
  time zone, static address and Remote Desktop. It waits, ejects the media and deletes
  the answer CD. Every secret it creates (API tokens, the local password) is printed at
  the end, from a root-only file you shred afterwards. Runbook steps 3 and 4 shrink to
  "run it, then sign in".
- **DC rotation**: `orchestration/Invoke-LabDcRotation.ps1 -Stage Add | Retire | Abort`
  replaces a DC with a new replica from the current template: FSMO roles and the PDC's time
  source move, every DNS client in the lab is repointed, then the old DC is demoted, its
  DNS leftovers and computer object removed and its VM destroyed. `-Force` seizes roles
  and cleans up a DC that can't be reached.

Changed (product):
- **OU `Users` → `People`**, with `placement.standard_users`. A top-level OU can't share a
  name with the built-in `CN=Users`; validation now rejects built-in container names.
- **MGMT Remote Desktop** is granted explicitly to the Tier 0 group only.
- **MGMT Remote Desktop sources**: new optional `site.yaml` setting
  `network.remote_desktop_from` (e.g. your workstation's LAN) adds networks to the lab
  subnet. Optional, so still a minor version.
- **DC Remote Desktop**: every new DC turns it on for the lab subnet (NLA on); new
  validation `RDP-001` (High). Existing DCs get it at their next rotation.
- **DCs** also get the DFS management tools (`dfsrdiag`).
- **MGMT RSAT is configurable** (`rsat:` on the MGMT role). The default, `standard`, is
  what the lab uses: AD DS/LDS, DNS, Group Policy and Server Manager (was the first three).
  Add capability names for more; `all` installs every RSAT tool, which took over 3 hours
  per MGMT on the first build, so it isn't the default.

Fixed, pipeline:
- **Guest identity.** Two clones shared a DHCP address and a DC's setup went to the wrong
  VM. Sessions are now accepted only from the guest with the VM's MAC (from Proxmox), the
  VM's current address comes from its guest agent, and a guest already set up as another
  instance is refused. Root cause: the template kept the build VM's DHCP lease; it is now
  cleared before sysprep (and the runbook asks for an authoritative DHCP server).
- Proxmox API calls skip .NET's header validation (`PVEAPIToken=` was rejected before any
  request) and never print token secrets.
- Runbook step 5 sets up git on MGMT-00 (a copied repo has no `.git`), and the site
  pre-flight stops if the repo isn't a git repository.
- Site pre-flight: ISO names compared case-sensitively, as Proxmox does; only live
  (`Reachable`) ARP entries count as an address in use.
- DC finalize: the DFSR poll is best-effort, and it waits for replication and Group Policy
  queries to answer before validation (a new DC failed REPL-001 with credential errors and
  passed on -Retry).
- Retiring a machine removes its AAAA records too, and DC Retire removes any Tailscale
  address left under the domain, gc and partition names.
- `REPL-002` counts a partner as stale after 3 hours without a successful replication (was 1):
  a quiet domain replicates hourly, so an hour was a false alarm waiting to happen.
- Bootstrap may take up to 6 hours before the orchestrator gives up (was 2), and the
  guest task up to 8 (was 4): a MGMT installing every RSAT tool took over 3 hours.
- MGMT handover: the lock-down left every handed-over file with an empty ACL (unreadable,
  even elevated). The protected ACL now goes on `C:\MidCoastLab` only, everything below is
  reset to inherit it, and the handover checks a repo file grants the lab group.
- MGMT Remote Desktop: turned on through the Terminal Services provider, TermService set to
  automatic and started, firewall rules found by group (a miss is an error, not silence).
  New validation `MGMT-007` (Critical): RDP on, listening on 3389, firewall rule enabled.
- The bootstrap task's settings lost `-StartWhenAvailable -MultipleInstances IgnoreNew` to a
  misplaced comment in an earlier v1.4 change; restored.
- The orchestrator never tries a guest's Tailscale address for WinRM (guests allow it from
  MGMT's lab addresses only).
- Windows 11 guests: every orchestrator session allows scripts for that session (client
  editions default to `Restricted`), and pipeline-built MGMTs are set to `RemoteSigned`.

Fixed, templates:
- Windows 11 clones no longer stop at OOBE's "Who's going to use this device?": the clone
  answer file creates a local account, `MidCoastSetup`, which bootstrap deletes at its first
  stage (enabling the built-in Administrator, the first attempt, wasn't enough). Needs a
  Windows 11 template rebuilt from this version.
- Windows 11 build: registry keys are created only when missing (`New-Item -Force` failed
  on `Control\BitLocker` and stopped the build before WinRM came up); client tweaks can no
  longer stop a build.
- Finalize removes per-user Appx packages on Server too (Edge), stops Edge's updater and
  retries sysprep, naming the blocking package.

Fixed, MGMT toolchain and setup:
- Installs the Visual C++ runtime (KeePassXC needs it), handles KeePassXC's renamed MSI,
  initialises a fresh PSResourceGet store, and reports RSAT pending a restart.
- `proxmox-setup.sh` keeps API token comments consistent.
- `.gitattributes` keeps shell scripts LF.

Docs:
- Reading order (README → NEW-SITE → generated RUNBOOK); NEW-SITE covers installing Git
  (with or without winget), unblocking files from a zip, and placeholders.
- Runbook spelled out: ISO names and download links (step 2), and domain join with the
  vault password, DNS, Remote Desktop and a way back in (step 8).
- First-build order: both templates are built before Phase 1 (step 7), and the runbook
  ends by replacing MGMT-00 with a pipeline-built MGMT (step 9), so MGMT-00 lives hours,
  not weeks.

- **Terraform guard**: an apply may delete only the VMs the run names (`-AllowDelete`), and
  never this machine or a replace. An emptied or damaged ledger can no longer turn into a
  plan that destroys the DCs.

Known gaps: a reset command for a failed phase; Terraform's
"-state is deprecated" warning (harmless).

## v1.3 (Oct 2026): smaller footprint

Less RAM and disk for the same lab. No site has to change `site.yaml`, unless its VM
storage can't do linked clones (then add `proxmox.clone_mode: full`), so this is a
minor version.

Changed:
- **Right-sized VMs**: DC 4 GB RAM / 50 GB disk (was 8 GB / 80 GB), ADES 6 GB (was 8 GB).
  Phase 1 peak RAM 32 GB → 24 GB; full lab 44 GB → 34 GB.
- **Linked clones**: VMs are linked clones of their template, storing only their changes.
  Needs LVM-thin, ZFS or Ceph RBD with templates and VMs on the same storage; checked by
  validation, the live pre-flight and `proxmox-setup.sh check`. `proxmox.clone_mode: full`
  in site.yaml keeps full clones. The mode is recorded per instance in the ledger
  (`clone_mode`), so changing it later only affects new VMs. On node-local storage,
  linked clones can't migrate to another node.
- **Versioned templates**: each `Build-LabTemplate.ps1` run creates a new version
  (`<family>-<YYMMDD>-<NN>`) in the family's VMID range (WIN2022 +100–123, WIN11
  +124–147) instead of replacing the template. Each instance is pinned to the version it
  was cloned from (`template_vmid` in the ledger); unused superseded versions are deleted
  automatically. lab.yaml: template `vmid_offset` → `vmid_offsets: { first, last }`.

Added:
- **Memory ballooning**: `memory_min_mb` per role (floor), Terraform sets it as the
  balloon minimum; templates install and enable the VirtIO balloon service; MGMT-00 is
  created with ballooning. New validation `MEM-001` (Low).
- Ledger `templates:` list and validation of template versions and pins.
- Validation: a role's `disk_gb` can't be smaller than its template's (clones can't shrink).

Deferred: Server Core for DCs (see docs/decisions.md).

## v1.2 (Oct 2026): portable

The repo can be handed to another engineer and built on their own Proxmox, domain
and Microsoft 365 tenant, with everything else the same.

**Breaking for v1.1 inventories** (no v1.1 site was ever deployed, so this stays a
minor version):
- Per-site settings moved out of `inventory/lab.yaml` into **`inventory/site.yaml`**
  (domains, administrators, subnet, gateway, DNS forwarders, NTP, Proxmox node,
  endpoint, bridge, storages, VMID base, ISO names). `site.template.yaml` is the blank
  copy; the shipped `site.yaml` is an example (`example.com`).
- Addresses are host numbers (`host`) on the site subnet; VMIDs are offsets
  (`vmid_offset`) from the site's `proxmox.vmid_base`.
- The lab subnet must be exactly a /24 network address.

Added:
- `Resolve-LabInventory` / `inventory/resolved/inventory.json`: lab.yaml + site.yaml
  merged; Terraform, Packer and guests read the resolved copy.
- `orchestration/Test-LabSite.ps1`: live pre-flight (Proxmox, storages, bridge, ISOs,
  pool, VMID collisions, lab addresses in use). Build-LabTemplate, Invoke-LabPhase and
  Invoke-LabMgmtRotation run it first.
- `setup/New-LabSiteKit.ps1`: writes `out/site-kit/<site>/RUNBOOK.md` and
  `proxmox-setup.sh` with the site's values filled in.
- `setup/proxmox/proxmox-setup.sh` (replaces `New-ProvisioningAccount.sh`): root-side
  pre-flight, then pool, role, `terraform-prov@pve`, tokens, ACLs and the MGMT-00 VM.
- New validation: placeholders left in `site.yaml`, product keys in `site.yaml` and site
  keys in `lab.yaml`, /24 network address, gateway placement, `vmid_base` ≥ 100, ISOs on
  the ISO storage, Windows (not IANA) time zone IDs, site name, and a ledger that doesn't
  fit the site.
- `docs/NEW-SITE.md` (handoff guide); README requirements (hardware, software, licensing).

Fixed:
- Guests read `inventory.json` as UTF-8 (non-ASCII administrator names).

## v1.1 (Oct 2026)

- AD domain moved off `.local` to a subdomain of an owned domain; lab subnet moved off
  `192.168.1.0/24`.
- Tiered OU structure (`Admin/Tier0|1|2`) and per-object tiers; enforcement deferred.
- Hostnames `<Role>-<YYMMDD>-<NN>` (two-digit year, 15-character limit).
- DC and MGMT slot pools; pipeline replacement of MGMT (Prepare / Complete / Abort).
- Instance ledger (`inventory/instances.yaml`); Terraform guard against destroying
  active instances.

## v1.0

Original architecture document and inventory.
