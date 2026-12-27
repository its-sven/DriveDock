# Changelog

All notable changes to DriveDock. The format follows [Keep a Changelog](https://keepachangelog.com/),
versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.7.2] – 2026-12-27

### Fixed
- A server that comes back after a longer outage (NAS or VPN server restarted) is reconnected
  within about half a minute instead of up to 5 minutes. DriveDock now keeps checking an
  unreachable server every 20 seconds; this check doesn't log in. After a failed login or mount
  it still waits longer each time.

## [0.7.1] – 2026-12-27

### Fixed
- When the server rejects a password, DriveDock disconnects that server's shares, so macOS
  doesn't keep retrying the old password for each of them. Shares with open files stay connected
  and are named; other servers and accounts are not touched. If the connection drops right after
  a password change, macOS can still retry once per share before DriveDock notices.
- Selected shares that were renamed or removed on the server no longer stay *Connected*; the
  password is also checked every 15 minutes for servers with selected shares.
- A network drive of another server or account mounted on one of DriveDock's folders is no
  longer counted as connected, mounted over or disconnected.
- Passwords with umlauts, ß, € or other non-ASCII characters work: they reached the server in a
  different form than entered and were rejected as wrong.
- Disconnecting a share whose server stopped answering no longer freezes the whole app (menu
  bar and windows) for minutes; after 20 seconds it reports that the server isn't responding.
- **No more repeated logins with a rejected password** while the shares of a *Connect All
  Shares* server are still connected: after a password change on the server, the regular look
  for new shares logged in with the old password every 20 seconds – the account lockout
  DriveDock is meant to prevent. Selecting such a server in the settings no longer tries either.
- Saving a server no longer reconnects it when you had disconnected it, and changing only its
  color, name or shares no longer logs in again. A rejected login is only retried once the login
  data or the password changed.
- The switch of a server without *Connect Automatically* stays on while it connects and while
  any of its shares is mounted – so it can disconnect a server where some shares failed. After a
  relaunch such a server with *Connect All Shares* looks its shares up again instead of showing
  *Not connected* while they are mounted.
- Removing or renaming a server also removes its old folder: Finder's `.DS_Store` kept it there.
- A manual Connect that had to wait for a running attempt may ask the keychain again.
- Moving the old mount folder: open files on a share stop the move before anything is
  disconnected (before, all other shares were disconnected first, on every launch). Files of the
  user hidden below a mounted share cost at most one disconnect. A link to the real folder
  through another path (`/System/Volumes/Data/…`) counts as correct.
- `DOMAIN\user` typed into the user field works: the domain moves to its own field. Before, the
  server was asked for an account with that whole name and rejected it.
- Search hits on Samba servers can be opened and shown in Finder. They were listed, but with the
  server's path instead of the one on this Mac, so opening them did nothing.
- The search field stays at the top of the search window; without hits it sat in the middle and
  jumped up with the first results.
- Return in the search window only opens a hit of the current results, not one left from the
  query before the last keystroke.
- "No Server Selected" was not translated into German (the localization check now also finds
  texts on the line after the view).
- *Location in Finder* in the server settings shows `~/Netzlaufwerke/…` instead of the real
  folder.
- Shares with a name too long for the column of the server's list are no longer missing when a word
  in the name starts like a share type (e.g. "Diskstation") or a space falls on the column boundary.
- Building from source with only the Command Line Tools works again; the search window needed
  Xcode to compile.

### Added
- **Try Again** in the server settings while a server has a problem – after a rejected login or
  a keychain that didn't release the password, and to skip the wait for a server that was gone.
- A clear message when macOS doesn't allow DriveDock to access the local network, instead of
  *Server not reachable*.
- Addresses like `smb://user@server/Share` or `\\server\Share` pasted into the server field are
  split into protocol, server, port, user and share.
- On the first launch (no servers yet) the server window opens.
- Removing a server whose share stays busy logs that once, not on every pass.
- Disconnecting from a server that stopped answering no longer keeps showing an error after
  the shares are gone.

## [0.7.0] – 2026-12-06

### Added
- **Search in network drives** (magnifying glass in the menu, ⌘F): finds files in the connected
  shares through the file server's own index and opens them by path. On current macOS (seen on 27.2), Finder
  only searches SMB shares through the server, and its hits from Windows servers can't be
  opened ("The alias … can't be opened because the original item can't be found"); DriveDock's
  search doesn't have that problem. Several words must all appear in the name; optionally the
  indexed content is searched as well. Results can be opened, shown in Finder, dragged
  elsewhere and copied as Mac or Windows path (`\\server\share\…`).
- A hint when a server offers no search (on Windows: the *Windows Search Service* feature is
  missing or the shared folders aren't in its index).

### Changed
- **Shares are now mounted outside the home folder**, in `/Users/Shared/DriveDock/<user>/` (only
  you can open your folder), and `~/Netzlaufwerke` / `~/Network Drives` is a link to it. With
  the mounts inside the home folder, Spotlight answered searches for it with the files of servers
  that offer a search (Windows Search): the storage overview counted hundreds of GB of server
  files as *Documents* and listed them under large files – where *Delete* deletes them on the
  server. Old paths keep working through the link, e.g. linked images in InDesign or
  Illustrator documents; the Finder sidebar entries are moved along. The first launch of this
  version disconnects the shares once and moves the folder. If the folder contains files that
  aren't DriveDock's, nothing is disconnected; if a share can't be disconnected (a file is open),
  the folder stays where it is. Either way the next launch tries again.
- Several failed shares with the same error are summarized: "A, B, C +5: Server not responding
  (timeout)" instead of one entry per share.
- The reachability check gives a network that is still coming up (Wi-Fi, VPN) its full 3 seconds
  instead of failing right away, and checks all addresses of a server at the same time.

### Fixed
- A server that stops answering no longer flips between *Connected* and *Server not reachable*
  every few seconds. While macOS still lists its shares, they don't work either, so DriveDock now
  stays at *not reachable* until a check gets through again.
- A share that timed out once while the others mounted (common right after waking up) was
  treated as "no access" and left out for 15 minutes. That now takes three timeouts in a row;
  until then, DriveDock keeps retrying it.
- If loading the share list failed before the first successful load (e.g. *Broken pipe*), the
  server showed *No accessible shares found* and waited 15 minutes. It now retries like any
  other failure.
- *Resource busy* after waking up (macOS is still releasing the previous connection) is retried
  after 5 seconds instead of being shown as an error with the normal waiting time.
- The partial status no longer ends in an empty "– " when a share went away during a connect.
- A mount tool that couldn't be started now says why, instead of a cryptic
  `(file "…/with-password.exp" line 3)`.

## [0.6.0] – 2026-11-22

### Changed
- Much lighter over long uptimes: the menu and the server window are now built when they open
  and released completely when they close. Before, their hidden views kept re-rendering on every
  status change and grew to 150 MB after nine days; DriveDock now stays around 15 MB.
- Servers that stay unreachable are retried less and less often (20 seconds up to 5 minutes)
  instead of every 20 seconds; waking up, a new network or *Connect* tries again right away.
  Bursts of events (wake, network change, unmounts) lead to a single check.
- A server that still has all its shares mounted is shown as connected right away after a
  restart, without logging in to it again first.
- Opening the server window no longer puts the cursor into the server name field.

### Fixed
- Servers with long share lists (more than about 2 KB of `smbutil` output, e.g. with many home
  shares) read as an empty list when logging in with user and password, and a profile with
  *Connect All Shares* then disconnected all its shares. The full list is read now, and an
  empty list is treated as an error and never disconnects anything.
- DriveDock could hang when quitting – and then not start again – while a server stopped
  answering in the middle of a reconnect: AppKit's volume observer read the hanging volume.
  Unmounts are now noticed through kernel events, which touch no volume.
- A share or comment containing the word "password" could make a login look rejected.
- Share names with spaces or umlauts (e.g. "USB Disk") were cut off or skipped.
- An expired Kerberos ticket on domain-login servers stopped all retries like a wrong password.
- A damaged `connections.json` or keychain entry could be overwritten by the next save; a copy
  of the server list is now kept, and unreadable entries no longer take the others with them.
- Empty share folders left behind by a crash are cleaned up; WebDAV servers can be added
  without a path.
- *Open in Finder* and removing a server's Finder entry no longer block the UI.
- A second DriveDock started at login while another one was still quitting no longer exits.

### Added
- Unit tests (`make test`, also run on every push).
- Demo mode with made-up servers (`make demo`) and `make screenshots`, which captures the
  README screenshots from it.

## [0.5.2] – 2026-10-27

### Changed
- All server passwords now live in a single keychain item. Without an Apple Team ID macOS asks
  for keychain access after every update – now once instead of once per server. Passwords from
  earlier versions are moved over automatically the first time they are needed.
- Keychain access runs one call at a time in the background and is cached in memory: a pending
  keychain prompt can no longer freeze the UI or hold up other servers, reconnects don't touch
  the keychain, and a denied prompt is not repeated until you click *Connect*.
- Switches and *Connect*/*Disconnect* react immediately; disconnecting shows "Disconnecting …"
  and unmounts all shares of a server in parallel.
- Shares appear one by one while a server connects instead of all at the end.
- Finder sidebar lookups (*General* page, saving a server) run off the main thread.

### Fixed
- Servers that log in with the Mac's domain login no longer read the keychain at all.
- Checking whether a share is mounted no longer touches the file system, which could stall
  the UI when a server is unreachable.
- A server named "." or ".." can't point its folder at the mount root or the home folder.

### Documentation
- Corrected: a self-signed certificate does not prevent the keychain prompt after updates
  (only an Apple Team ID does); it keeps privacy permissions such as local network access.

## [0.5.1] – 2026-10-27

### Fixed
- Crash right after launch or wake while several shares connected at the same time: the mount
  table was read with `getmntinfo()`, which isn't thread-safe; DriveDock now uses `getfsstat()`
  with its own buffer.
- Cleaning up empty share folders could in a rare race delete the contents of a share that
  got mounted at that moment; it now uses `rmdir`, which never deletes contents.
- A command line tool that didn't exit (e.g. `mount_smbfs` stuck in the kernel) could leave a
  server on "Connecting …" until restart. Tools now get a hard deadline (terminate, then kill,
  then give up), and a timed-out mount under `expect` takes its child process down too.
- Disconnecting, editing or removing a server while it was connecting could leave shares
  mounted with the toggle off, mounts from the old login, or orphan mounts. Outdated connect
  attempts now undo their mounts, and a disconnected server stays disconnected.
- Possible crash of the activity log when the disk is full.
- Resolving old Finder sidebar entries could try to mount an offline server and show UI.
- A profile whose folder is itself a mount point no longer retries every second.
- Server names that map to the same folder (e.g. "A/B" and "A - B") are now made unique.

### Changed
- Blocking work (mounting, keychain, share lists) runs on its own queue instead of Swift's
  cooperative thread pool, unmounting never shows UI and has a timeout, and the UI reads a
  cached mount table and only re-renders on real changes – memory use dropped from about
  90 MB to about 25 MB.

## [0.5.0] – 2026-10-19

### Added
- English user interface. DriveDock now follows the system language (English or German);
  more languages can be added as `Resources/<language>.lproj` (see CONTRIBUTING.md).
- Credit line with a link to the GitHub project at the bottom of the *General* settings page.
- `make check` / `scripts/check-localization.py`: verifies that every UI text is translated, also in CI.

### Changed
- New installations use `~/Network Drives` as the folder for the server profiles
  (`~/Netzlaufwerke` on German systems). Existing installations keep their folder.
- Homebrew cask uses the Homebrew 7 install-step format.

## [0.4.0] – 2026-10-16

First public release.

### Added
- Menu bar app that keeps SMB and WebDAV shares mounted and reconnects after sleep,
  network changes and VPN connects.
- Server profiles (server + login) with several shares each, shown as a folder with its own
  Finder sidebar entry; several users on the same server at the same time.
- "Connect all shares" mode with per-share opt-out and automatic pickup of new shares.
- Share list loaded from the server, with search and select all / none.
- Login with user and password or with the Mac's domain login (Kerberos), and a choice of
  connecting by IP address or server name.
- Detection of shares without permission ("no access"); a wrong password stops automatic
  retries to avoid account lockouts.
- Colors per server, duplicating a server, launch at login.
- Activity log at `~/Library/Logs/DriveDock.log`.
- Universal build (Apple Silicon and Intel), DMG and ZIP releases, Homebrew cask.

[Unreleased]: https://github.com/its-sven/DriveDock/compare/v0.7.2...HEAD
[0.7.2]: https://github.com/its-sven/DriveDock/compare/v0.7.1...v0.7.2
[0.7.1]: https://github.com/its-sven/DriveDock/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/its-sven/DriveDock/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/its-sven/DriveDock/compare/v0.5.2...v0.6.0
[0.5.2]: https://github.com/its-sven/DriveDock/compare/v0.5.1...v0.5.2
[0.5.1]: https://github.com/its-sven/DriveDock/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/its-sven/DriveDock/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/its-sven/DriveDock/releases/tag/v0.4.0
