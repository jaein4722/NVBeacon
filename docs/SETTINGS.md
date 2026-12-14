# Settings Layout and Wording

NVBeacon has three clients: macOS, iPhone and iPad, and Windows (in the works). Each implements its own settings screen; the rules, names and glossary below are shared so that a setting looks and reads the same everywhere.

## Tabs

| Tab | Contents |
| --- | --- |
| General | Launch at login, updates (macOS), language, Dock icon (macOS), shortcut to show NVBeacon |
| Servers | Server list and order, adding servers, the selected server's connection, authentication, password, username for my processes, SSH connection reuse, query commands and connection test |
| Monitoring | Refresh interval, busy GPU detection, highlighting your own processes, host information, GPU history |
| Notifications | Permission, GPU idle alert thresholds, server connection alerts, active watches, recent history |
| Display | Menu bar text (macOS) or tray icon (Windows), display mode (popover or window), keep window on top, theme, popover width and height, closing on outside click |
| Advanced | Server backup, import and transfer, diagnostic information, reloading and clearing saved settings |
| About | App identity, version and build, links, open source licenses (Windows), runtime snapshot |

## macOS

Under General → Language, choose System or one of the languages in `Shared/Localization` (English, 한국어, 简体中文), each listed by its own name. System follows the first supported language in the macOS preference order.

## Windows

General → Language offers the same choices as macOS. System follows the Windows display language.

Windows has no update or Dock icon settings. Its own settings:

- Display → Tray Icon: the badge style (Average + Busy, Average Util, Busy Count or Icon Only) and Color by load.
- Advanced → Saved Settings: Open settings.json.
- About: a Current Configuration card and Open Source Licenses.

In the Microsoft Store build, General → Startup has no toggle. The package's startup task launches NVBeacon at login, and an Open Startup Settings button leads to Windows Settings › Apps › Startup, where it is turned off. That build keeps its settings in the package's own folder and its saved passwords under their own Credential Manager names, so it shares neither with a copy from the GitHub installer; servers move between the two with export and import.

## iPhone and iPad

iOS has one Settings screen instead of tabs. Its sections follow the desktop tab order and names, and leave out what does not exist on iOS:

| Section | Contents |
| --- | --- |
| General | Language: System, English, 한국어 or 简体中文 |
| Monitoring | Refresh interval; the footer explains that iOS pauses collection in the background |
| GPUs and Processes | Busy GPU detection and its threshold, highlighting your own processes |
| Host Information | CPU, memory (RAM / Swap), network |
| Display | Theme |
| Advanced | Transfer from Mac, server import and export, diagnostic information |
| About | Version and build, open source licenses, links |

Monitoring, GPUs and Processes, and Host Information hold what the desktop Monitoring tab holds. On the desktop the first of these sections is titled Collection; all are 수집 in Korean.

- The server list is the main screen. Per-server settings (connection, authentication, reuse, commands, host key trust) and connection tips live only in the server editor, as in the desktop Servers tab. The server list's toolbar menu also offers the Advanced transfer, import and export actions.
- Platform notes, such as monitoring pausing in the background, go in a section footer rather than in a text row.
- Desktop-only settings (launch at login, Dock icon, display mode, popover size, alert thresholds, server connection alerts, the shortcut to show NVBeacon) are omitted, not shown disabled.
- Username for my processes is not on iOS yet; iOS highlights the login user's processes. Backups keep the setting, so a desktop import restores it.

## Rules

1. **Group by task.** A tab holds one kind of task. Do not add a setting to a tab because it has room.
2. **Per-server settings live only in Servers.** Everything that applies to the selected server (connection, commands, reuse, test) is there, and nothing global is.
3. **Two places for help text.** Help for one item is a single caption line under its label. A note that covers a whole section is the section footer. Longer help for one item opens from a `?` button. No free-standing text rows, except transient status such as an import result.
4. **Dependent controls.** Controls that depend on a switch stay visible and are disabled while the switch is off. Fields that belong to one choice of a picker (a fixed height, password fields, a threshold for one detection mode) appear only for that choice.
5. **Order.** Common settings first. Reloading and clearing saved settings come last. Deleting a server, the history or all saved settings uses a red button and asks for confirmation.
6. **Ranges and defaults.** Numeric fields state their range and default in the caption, for example `1–300 s · Default 10 s`.
7. **One name everywhere.** A setting that exists on several clients uses the same English and Korean label on each, even when the control differs (a stepper on macOS, a picker on iOS).

## Adding or Moving a Setting

1. Choose the tab (and the iOS section) with rules 1 and 2.
2. Decide for each client whether it applies. Leave it out where the feature does not exist; do not show it disabled.
3. Use the same label on every client and follow the wording rules. Add a glossary row for a new concept.
4. Update the tables in this document in the same change.

## Wording

- English: section headers, buttons and menu items use title case ("Check Now", "Keep Window on Top"). Labels of rows, switches and pickers use sentence case ("Refresh interval", "Keep window on top").
- Buttons that open another window or ask a question end with an ellipsis ("Delete History…").
- Korean: use the glossary below and no English words except product names, commands and units.

## Glossary

| Concept | English | Korean |
| --- | --- | --- |
| Periodic remote query | collection, refresh | 수집, 새로고침 |
| Monitoring tab or section | Monitoring | 수집 |
| Refresh interval | Refresh interval | 새로고침 주기 |
| Busy GPU | busy | 사용 중 |
| Idle GPU | idle | 유휴 |
| Threshold | threshold | 기준 |
| Process or GPU alert subscription | watch | 감시 |
| Notification | notification, alert | 알림 |
| Process owner check | owner check | 소유자 확인 |
| User whose processes are highlighted | username for my processes | 내 프로세스 사용자 이름 |
| Server stopped answering refreshes | disconnected | 연결 끊김 |
| Server answers again | reconnected | 다시 연결됨 |
| System-wide key combination | shortcut | 단축키 |
| Shift, Control, Option or Alt, Command | modifier key | 보조 키 |
| macOS Keychain | Keychain | 키체인 |
| SSH identity file | key file | 키 파일 |
| Popover / window | popover / window | 팝오버 / 창 |
| SSH destination (`user@host` or an alias) | SSH target | SSH 대상 |
| Process reported by `nvidia-smi` | compute process | 연산 프로세스 |
| Swap space | Swap | 스왑 |
| Sparkle appcast | update feed | 업데이트 피드 |
