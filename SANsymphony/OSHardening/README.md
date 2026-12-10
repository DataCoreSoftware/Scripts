# DCS Windows Hardening Tool

This repository provides the **DCS Hardening Tool** (`DcsHardeningTool.ps1`) to **apply**, **audit**, **backup**, and **restore** operating system hardening configurations using **HardeningKitty**.

`DcsHardeningTool.ps1` is the main entrypoint of this repository.  
Other standalone scripts are kept under `Examples\` as reference only.

---

## Scope and Supported Platforms

This tool is designed for **Windows Server editions**, based on the OS hardening profiles included in this repository:

- **Windows Server 2016** (Profile file: `datacore_ws2016.json`)
- **Windows Server 2019** (Profile file: `datacore_ws2019.json`)
- **Windows Server 2022** (Profile file: `datacore_ws2022.json`)
- **Windows Server 2025** (Profile file: `datacore_ws2025.json`)

The tool automatically detects the running operating system.  
If no matching OS hardening profile is found in the repository, execution stops with a clear message.

---

### OS Hardening Profiles

Each supported Windows Server version is mapped to a specific **OS Hardening Profile** (JSON).

- Profile files are stored in: `os-hardening-profiles\`
- Each profile references one or more HardeningKitty finding lists stored in: `lists\`
- Every profile includes `finding_list_datacore_sansymphony_remote_management.csv`, which opens the firewall for the DataCore installation and update wizards (see [Remote management firewall rules](#remote-management-firewall-rules))

**Important (used for parameters):**  
When running in Non-Interactive mode, the `-OsHardeningProfile` parameter expects a **Profile ID** (for example: `DCS-WS2019`, `DCS-WS2022`, `DCS-WS2025`) rather than a JSON filename.

This design allows version-controlled hardening definitions per OS release.

---

### SANsymphony Compatibility

This hardening repository is validated for use with:

- **SANsymphony PSP20**
- **SANsymphony PSP21**
- **SANsymphony PSP22**
- **SANsymphony PSP22 Update 1**

---

## What the Tool Does

`DcsHardeningTool.ps1` provides four main actions:

1. **Apply OS Hardening**  
   Applies the selected hardening finding lists using HardeningKitty (HailMary). Writes a **CSV report** and **log file** per list and reports any setting that failed to apply.

2. **Run OS Hardening Audit**  
   Runs an audit and produces **CSV reports** and **log files**.

3. **Backup current system configuration**  
   Exports the current value of every setting in the selected OS hardening profile's finding lists into one timestamped **CSV backup**.

4. **Restore system configuration from a backup CSV**  
   Reapplies settings from a backup CSV created by the backup action, and writes a **CSV report** and **log file**. With HardeningKitty 0.9.4 or later, settings that did not exist when the backup was taken are removed again; HardeningKitty 0.9.0 sets them to the list's default value instead.  
   Backups created by earlier versions of this tool only cover HardeningKitty's default finding list, not the DataCore lists.  
   Before restoring, the tool corrects a temporary copy of the backup so HardeningKitty can apply it: account policy words that `net accounts` prints but does not accept (such as password history `None`) become numbers, and SIDs in user rights get secedit's `*` prefix.  
   Firewall rules from `finding_list_datacore_sansymphony_remote_management.csv` that did not exist when the backup was taken are removed again. While Windows Firewall is on, they are removed at the next start instead (see [Restart after Apply and Restore](#restart-after-apply-and-restore)).

   A PowerShell transcript of Apply, Restore or Audit may contain `Exception calling ".ctor" ... Parameter name: sddlForm`. HardeningKitty raises and catches this itself when a user right names an account rather than a SID (for example `Guest`); nothing fails because of it. Likewise, a transcript of Audit or Backup taken before Apply may show `Get-NetFirewallRule ... ObjectNotFound` for the DataCore Remote Management rules: HardeningKitty catches it while checking whether the rules exist, and nothing is shown on screen.

### Restart after Apply and Restore

Restart the server after Apply and after Restore. The tool reminds you when it finishes.

Some settings only take effect after a restart. For example, Apply turns Windows Firewall on, and Restore turns it off again, only when the server restarts.

If the firewall is on, Restore keeps the DataCore remote management firewall rules until the restart, so the server can still be managed remotely (WMI, SMB). A one-time scheduled task, `DcsHardening - Remove firewall rules at startup`, removes them when the server restarts and then deletes itself. If you run Apply before that restart, the task is cancelled.

---

## Requirements

- An operating system with a matching profile present in `os-hardening-profiles\`
- PowerShell
- Run PowerShell **as Administrator** (recommended / typically required)

---

## HardeningKitty Dependency

`settings.json` pins the HardeningKitty version (currently **0.9.0**). The tool downloads it into `HardeningKitty\` if it is missing or if a different version is installed.

For offline environments, manually place the contents of the HardeningKitty release (`HardeningKitty.psm1`, `HardeningKitty.psd1` and the `lists\` folder) in `HardeningKitty\`. If the pinned version cannot be downloaded, the tool continues with the installed version and prints a warning.

HardeningKitty 0.9.4 is not used yet. In 0.9.4, every user rights and `secedit` setting fails to apply ([scipag/HardeningKitty#77](https://github.com/scipag/HardeningKitty/issues/77)). Move to the first release that fixes it.

From HardeningKitty 0.9.4, finding lists are verified against a signed manifest of the official lists. The DataCore lists are custom lists by design. HardeningKitty therefore reports them as "custom / unverified" during audits and logs an "UNVERIFIED finding list" warning when they are applied. The tool passes `-AllowCustomList` for Apply and Restore when the installed HardeningKitty supports it.

---

## Execution Modes and Examples

### Interactive Mode (Default)

Open PowerShell as Administrator, navigate to the repository root, and run:

```
.\DcsHardeningTool.ps1
```

Follow the on-screen menu.

---

### Non-Interactive Mode (Automation)

Non-Interactive mode is intended for automation and scripting scenarios.

**Examples:**

Run audit Non-interactive with OS profile ID `DCS-WS2025`:

```
.\DcsHardeningTool.ps1 -NonInteractive -ActionToRun Audit -OsHardeningProfile DCS-WS2025 -LocalRepositoryPath <Repository-Path>
```

Apply OS Hardening Non-interactive with auto selected OS profile:

```
.\DcsHardeningTool.ps1 -NonInteractive -ActionToRun Apply -OsHardeningProfile Auto -LocalRepositoryPath <Repository-Path>
```

Backup current system configuration Non-interactive:

```
.\DcsHardeningTool.ps1 -NonInteractive -ActionToRun Backup -LocalRepositoryPath <Repository-Path>
```

Restore current system configuration from a backup file Non-interactive:

```
.\DcsHardeningTool.ps1 -NonInteractive -ActionToRun Restore -RestoreBackupFile "Backup_YYYYMMDD_HHMMSS_NNN.csv" -LocalRepositoryPath <Repository-Path>
```

**Parameters:**

- `-ActionToRun` (required): `Apply | Audit | Backup | Restore`
- `-LocalRepositoryPath` (required): Path to repository root
- `-OsHardeningProfile` (optional, used by Apply, Audit and Backup): `Auto` or explicit **profile ID** (`DCS-WS2016`, `DCS-WS2019`, `DCS-WS2022`, `DCS-WS2025`)
- `-RestoreBackupFile` (required for Non-Interactive Restore): Backup CSV **full path** or **filename** (filename is resolved under `backups\`)

---

## Output Structure

The tool automatically creates and uses:

Logs\  
- Audit_Report_<os>_<timestamp>_<config>.csv  
- Audit_Log_<os>_<timestamp>_<config>.log  
- Apply_Report_<os>_<timestamp>_<config>.csv  
- Apply_Log_<os>_<timestamp>_<config>.log  
- Restore_Report_<timestamp>.csv  
- Restore_Log_<timestamp>.log  

backups\  
- Backup_<timestamp>.csv  

HardeningKitty\  
Local HardeningKitty module (auto-downloaded if missing or not the version pinned in `settings.json`)

---

## Repository Structure

- DcsHardeningTool.ps1  
  Main entrypoint (interactive + automation mode)

- os-hardening-profiles\  
  OS profile definitions (JSON)

- lists\  
  HardeningKitty finding lists (CSV)

- settings.json  
  HardeningKitty download configuration

- windows_hardening_original_lists\  
  Unmodified official HardeningKitty lists that the DataCore lists are based on

- Examples\  
  Standalone example scripts (non-entrypoint)

---

## DataCore Customizations

The lists in `lists\` are copies of the official lists in `windows_hardening_original_lists\` with these changes for SANsymphony. Carry them forward whenever a list is updated.

| Setting | Official value | DataCore value | OS | Why |
| :--- | :--- | :--- | :--- | :--- |
| Deny access to this computer from the network (CIS 2.2.22, Microsoft 10311) | Guests and local accounts that are administrators | `Guests` (Microsoft lists: `Guest`) | All | SANsymphony servers log on to each other with the local DcsAdmin administrator account |
| Deny log on through Remote Desktop Services (CIS 2.2.27, Microsoft 10312) | Guests and local accounts | `Guests` | All | Local administrator accounts can manage the servers over Remote Desktop |
| User Account Control: Admin Approval Mode for the Built-in Administrator account (CIS 2.3.17.1) | 1 | 0 | All | SANsymphony's default administrator is the built-in Administrator account |
| Apply local firewall rules, Public profile (CIS 9.3.4) | 0 | 1 | All | The SANsymphony installer adds its firewall rules (TCP 3793, iSCSI 3260, `dcsx.exe`) as local rules |
| DNS Client: Turn off multicast name resolution (LLMNR) | LLMNR off | Row removed (CIS and Microsoft lists) | All | Servers resolve each other's names, for example when adding a replication partner group |
| DNS Client: Configure multicast DNS / Turn off default IPv6 DNS servers (CIS 18.6.4.1 / 18.6.4.3) | 0 / 1 | 1 / 0 | WS2022, WS2025 | Name resolution between servers |
| DNS Client: Configure NetBIOS settings | CIS 2, Microsoft 0 | Removed from the Microsoft lists and the WS2019 CIS list; the WS2016, WS2022 and WS2025 CIS lists set 0 | WS2016, WS2019, WS2022, WS2025 | Under review: 0 disables NetBIOS name resolution |
| Attack Surface Reduction rules (CIS 18.10.42.6.x) | Enabled | Rows removed | WS2016 | Not supported on Windows Server 2016 |
| Require Network Level Authentication for Remote Desktop (CIS 18.10.56.3.9.4) | 1 | Row removed | WS2016 | Needed for SANsymphony on Windows Server 2016 |
| File Explorer: Configure Windows Defender SmartScreen (CIS 18.10.75.2.1.1) | 1 | Row removed | WS2016 | SmartScreen blocked `DataCore.exe` |
| Impersonate a client after authentication (CIS 2.2.33, Microsoft 10315) | Microsoft: also `RESTRICTED SERVICES\PrintSpoolerService`; CIS: without it | Both lists: the Print Spooler as its SID `S-1-5-99-216390572-1995538116-3857911515-2404958512-2623887229` | WS2025 | Windows cannot look up the account name, so secedit rejected the Microsoft row; CIS then removed the Print Spooler's right. The SID is derived from the service name and is the same on every server |

The WS2022 CIS lists (benchmark 4.0.0) carry the same edits as the WS2025 CIS lists (benchmark 1.0.0), except the WS2025-only Print Spooler entry: the two benchmarks share 479 of the 481 WS2022 settings.

Apply writes SIDs in user rights with secedit's `*` prefix (in a temporary copy of the list), because HardeningKitty 0.9.0 passes a SID whose account name cannot be looked up to secedit as an unknown name. Audit uses the list as it is.

Some CIS member-list rows grant a user right to a group that only exists with a role installed: "Create symbolic links (Member, Hyper-V)" (2.2.19.2, WS2016: 2.2.19) names Hyper-V's `NT VIRTUAL MACHINE\Virtual Machines`, and "Manage auditing and security log (DC and Exchange)" (2.2.38.2, WS2016: 2.2.38) names `NT AUTHORITY\EXCHANGE SERVERS`. When the group does not exist on the server, Apply, Restore and Audit leave these rows out and print them as "Skipped (not applicable)" instead of reporting a failure. The "(Member)" rows for the same rights still apply `BUILTIN\Administrators`.

The DC lists (`*_dc_machine.csv`) are kept for domain controllers and are not used by any OS hardening profile.

### Remote management firewall rules

Every OS hardening profile also applies `finding_list_datacore_sansymphony_remote_management.csv`, a DataCore list that is not based on an official one.

Hardening turns Windows Firewall on for every profile, with inbound connections blocked. The DataCore installation and update wizards (DIM-V, DIMh, Proxmox, and SDW when it updates another server) manage a server from another machine through WMI and the administrative share (`C$`). Windows ships the rules that allow these (the "Windows Management Instrumentation" and "File and Printer Sharing" groups) disabled. Without them, a wizard fails, for example at its Reboot step with "The operation has timed out", because it cannot reach the server again after restarting it.

The list creates three local inbound rules for all network profiles:

| ID | Rule | Allows |
| :--- | :--- | :--- |
| DCS-1 | DataCore Remote Management - RPC Endpoint Mapper (TCP-In) | TCP 135 |
| DCS-2 | DataCore Remote Management - WMI over dynamic RPC (TCP-In) | Dynamic RPC ports (49152-65535) |
| DCS-3 | DataCore Remote Management - SMB (TCP-In) | TCP 445 |

- Connections still need an administrator account: remote WMI and administrative shares are limited to administrators by default.
- HardeningKitty cannot limit a rule to a service or to remote addresses. DCS-2 therefore allows dynamic RPC to any RPC service, not only WMI. Customers can restrict the remote addresses of these rules, for example to their management hosts, with `Set-NetFirewallRule -DisplayName "<rule>" -RemoteAddress <addresses>`.
- The rules are local rules. They work because the Public profile keeps "Apply local firewall rules" on (CIS 9.3.4, see above); Domain and Private apply local rules by default.
- Hardening turns the firewall on only after a restart, so remote management keeps working until then even without these rules.
- SANsymphony itself does not need these rules: server-to-server and console traffic uses TCP 3793, and the DataCore Executive only uses WMI locally.
- Audit reports a rule as passed when it exists and is enabled.

---

## Updating Finding Lists

1. Copy the new official list from the pinned HardeningKitty release into `windows_hardening_original_lists\`. Check its SHA-256 against `lists\hardeningkitty_lists_manifest.psd1` in that release.
2. Create the DataCore list from it and apply the customizations above.
3. Point the OS hardening profile in `os-hardening-profiles\` at the new list.
4. Validate on the target OS with SANsymphony: Backup, Apply, Audit, SANsymphony checks, then Restore.

---

## Safety Notice

- Backup/Restore operations affect security configuration only (not a full system backup).
- Always validate hardening changes in non-production environments before broad deployment.

---

## Documentation

For more information, refer to the official [Operating System Hardening for SANsymphony](https://docs.datacore.com/Operating-System-Hardening-for-SANsymphony/Content/Windows-Hardening-for-SANsymphony/Help/Overview.htm) documentation.
