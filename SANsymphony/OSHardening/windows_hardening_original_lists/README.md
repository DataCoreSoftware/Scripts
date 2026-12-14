# Original Hardening Lists (HardeningKitty)

This folder contains **unmodified finding lists** from the official
**HardeningKitty** release used by this repository.

Source: https://github.com/scipag/HardeningKitty, release `v.0.9.4`, folder `lists\`.
The same lists are maintained in https://github.com/0x6d69636b/windows_hardening.

## Purpose

These lists are the **original upstream security baselines** (Microsoft, CIS).
They are stored locally to:

- Keep audits and hardening operations **reproducible**
- Avoid depending on upstream repository changes
- Provide a **baseline reference** for the DataCore-customized lists in `lists\`

## Scope

- The lists in this folder are **not modified**.
- Any security exceptions or tuning required for DataCore SANsymphony are
  made **outside of this folder**, in the DataCore lists in `lists\`.

## Integrity

HardeningKitty 0.9.4 ships a signed manifest (`lists\hardeningkitty_lists_manifest.psd1`)
with the SHA-256 of every official list. Every file below matches it.
The hashes are over the files as stored in git (LF line endings). With `core.autocrlf=true`,
checked-out copies use CRLF and hash differently, so verify with `git show HEAD:<file> | sha256sum`.

| File | SHA-256 (manifest) | Used by DataCore list |
| :--- | :--- | :--- |
| `finding_list_cis_microsoft_windows_server_2016_1607_3.0.0_machine.csv` | `7333ADE0E7F8B6F7DD2C6A73B0D8EBA4261B68955062D52335473BA4016C5990` | WS2016 CIS member / DC |
| `finding_list_cis_microsoft_windows_server_2016_1607_3.0.0_user.csv` | `D3D8E3DF310719FB3F006A933FECDA4F35A6EC4C22EACD6EECF29986ED232254` | WS2016 CIS user |
| `finding_list_cis_microsoft_windows_server_2019_1809_3.0.0_machine.csv` | `1750C209A3F98E9C94AC9220E813C2A84F9BE76465E55FB102DD13F32F6BCC14` | WS2019 CIS member / DC / machine |
| `finding_list_cis_microsoft_windows_server_2019_1809_3.0.0_user.csv` | `D3D8E3DF310719FB3F006A933FECDA4F35A6EC4C22EACD6EECF29986ED232254` | WS2019 CIS user |
| `finding_list_cis_microsoft_windows_server_2022_22h2_4.0.0_machine.csv` | `95124A4DDF5C01C1C4C3D0893E9E9FA363023044F57AC9ACE61BFA44F27A327C` | WS2022 CIS member / DC |
| `finding_list_cis_microsoft_windows_server_2022_22h2_4.0.0_user.csv` | `220FBFCFBBCD1AB1910DC689A1A4300DC1C4C2D3ED442B9F8F54CBE6B39E012D` | WS2022 CIS user |
| `finding_list_cis_microsoft_windows_server_2025_24h2_1.0.0_machine.csv` | `4A3DDB11C8F246BB323110B81345E77DF030D3F2B319EFF321704A4F948B8BBE` | WS2025 CIS member / DC / machine |
| `finding_list_cis_microsoft_windows_server_2025_24h2_1.0.0_user.csv` | `0A2C8354F8C4578F0925A598B1BC855A29FB54458B2465F7E174AB064DF9402B` | WS2025 CIS user |
| `finding_list_msft_security_baseline_windows_server_2022_21h2_member_machine.csv` | `40A8F4992877FBE045425CEB387AC69BBFA38472286B3B1194CBF93B1FCBB99E` | WS2022 Microsoft baseline |
| `finding_list_msft_security_baseline_windows_server_2025_2506_member_machine.csv` | `26BA8263AA80EA418176B96E395B6A407FC9F5E59543B9310076B582262B7F96` | WS2019 Microsoft baseline |
| `finding_list_msft_security_baseline_windows_server_2025_2602_member_machine.csv` | `EDC1F6A580735A12D5054CCB1333CDFF966B1C2040E3140267E356B5CDC13A94` | WS2025 Microsoft baseline |

## Execution

These lists are consumed by HardeningKitty as the execution engine.
HardeningKitty itself is downloaded separately (see `settings.json`).
