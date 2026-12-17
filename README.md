# <img src="docs/images/app-icon.png" width="40" height="40" alt="" align="absmiddle"> Localhost Manager

Localhost Manager is a native macOS app for managing local development services and DDEV projects. See what's using a port, start or stop a project, open its website, or jump to its folder in Finder.

**[Project website](https://rupertgermann.github.io/localhost-manager/)**: demo videos, screenshots and every feature on one page.

![Localhost Manager showing local Node.js, Python, and Docker services grouped by project](docs/images/localhost-manager.png)

## Install

Localhost Manager requires macOS 14 Sonoma or later and runs on Apple Silicon and Intel Macs.

1. Download the macOS ZIP from the [latest GitHub release](https://github.com/rupertgermann/localhost-manager/releases/latest).
2. Unzip the archive and move **Localhost Manager.app** to **Applications**.
3. Open **Localhost Manager**. The app uses an ad hoc signature and macOS may block the first launch. Verify the ZIP with the SHA-256 file on the release page before approving the app in **System Settings → Privacy & Security → Open Anyway**. See [Apple’s instructions for opening an app](https://support.apple.com/en-us/102445).

## Use the app

- Click a category above the list to filter services such as Docker, Node.js, or Python. **All** clears the category filter. You can also search by name, port, or working directory.
- Open the eye menu on a row to hide services with the same name or host port. Open **Settings** to see matching services and remove a rule. Rules only affect what the app displays.
- Choose **Add Project** and select a folder to group services by directory. Use **Edit** to assign a native service or **Assign** to assign a container.
- Use local folders and files for projects, service settings, and logs. Discovery skips network volumes.
- Click an address to open it in your browser. The app uses HTTP by default and HTTPS for port 443. Save a full web address on the service to use a different scheme or path.
- Click a local working directory to open it in Finder. Docker working directories can open in Finder when a bind mount maps them to a local folder.
- Add a working directory and **Start command** in **Edit** to let the app start and restart a native service. Jobs run under your macOS account and keep running when you quit the app. **Logs** shows captured output for managed jobs or a log file you specify for an external process.
- Each new managed run keeps up to 5 MiB each of stdout and stderr. When a file fills up, the oldest output is discarded. This continues while the app is closed. Starting a run keeps the current logs and the three most recent previous runs for that service. Logs from before this feature and log files selected for external services are left in place.
- Run Docker locally to see containers, published ports, and logs. You can start, stop, or restart containers independently. The app connects to a local Docker daemon via a Unix socket.
- Click the sun or moon in the title bar next to **Show DDEV instances** to switch between light and dark mode. The choice applies to both views and is remembered when you reopen the app.

### DDEV projects

Turn on **Show DDEV instances** and click a project. Its details appear beside the list. Click the project folder to open it in Finder, a web address to open it in your browser, or an editor button to open the project in VS Code or PhpStorm. The filter matches the project name, type, status and folder.

![DDEV project list and details with the project folder, website and editor buttons. The title bar contains the DDEV switch and appearance button.](docs/images/ddev-projects.png)

Use the project buttons and **Project Actions** to start, stop, restart or delete the selected project. The detail pane also provides Mailpit, XHGui, logs, a web-container shell, Xdebug, database snapshots and add-on updates when available. Deleting a project requires confirmation and defaults to taking a database snapshot. Skipping it is a separate choice.

**Configure Folder…** opens a form for creating or updating a DDEV project. **Global Actions** applies to all DDEV projects, including those hidden by the filter. The app runs commands through your installed tools and refreshes the project status afterwards. DDEV is optional for Local Services.

#### Pull a TYPO3 database or uploads from Deployer

This feature uses [TYPO3 Deployer Pull for DDEV](https://github.com/ErHaWeb/ddev-typo3-deployer-pull) by [Eric Harrer](https://github.com/ErHaWeb).

Select a running TYPO3 project and choose **Pull from Deployer…**. Select a source from the project’s `.hosts.yml`, choose a transfer, then click **Review Pull…**. Check the source, SSH alias and local target before confirming. The app prepares the included provider in the project’s `.ddev` folder on first use. Provider installation works offline and takes effect immediately.

| Transfer | Effect on the local project |
| --- | --- |
| Database and files | Imports the remote database, then mirrors uploads. If a file transfer fails, the database may already have been replaced. |
| Database only | Replaces the local database, updates the schema and clears TYPO3 caches. |
| Files only | Mirrors the directories in DDEV’s `upload_dirs` (default `fileadmin`). Files missing from the source can be deleted locally. |
| Download SQL dump | Saves a validated dump to `.ddev/.downloads/db.sql`. Use **Save Dump As…** to keep a private copy elsewhere or **Show Dump in Finder** to locate it. |

Database imports default to taking a local DDEV snapshot first. The app stops the import unless DDEV confirms the snapshot and lists it in the selected project. Back up uploaded files separately. The source data is copied without anonymization.

Localhost Manager includes a local patch to the v3.0.1 provider. Before mirroring any files, it checks that each upload folder resolves to a separate directory inside the project. It protects `.git` and `.ddev`, including when either points into an upload folder. It rejects duplicate or nested targets, including aliases through symlinks or differences in capitalization on case-insensitive volumes. All source folders must exist.

DDEV can clear `.ddev/.downloads` on every pull. Before starting, use **Save Dump As…** to keep an existing dump. Its source is unknown. After a download, the app offers only the new file from that successful transfer. If the provider needs reinstalling, the app stops when it finds customized files or an unrecognized add-on manifest.

Open **Project and SSH setup** in the pull window to find the project inventory and your SSH configuration. Every transfer requires DDEV 1.25 or later, rsync on your Mac and a Composer-based TYPO3 project with valid DDEV upload directories. Under `hosts` in the project-root `.hosts.yml`, give each source an absolute `deploy_path` containing Deployer’s `current` link. Set `hostname`, `remote_user` and `port` when needed. Configure the DDEV project name as a working SSH alias for the intended server in `~/.ssh/config`.

Exporting a SQL dump on the server requires TYPO3 Console 8 or 9 and a compatible MySQL or MariaDB dump client. Importing that dump also requires TYPO3 Console in the local DDEV project for `database:updateschema`. Mirroring uploads requires rsync on the server. See the [provider’s setup guide](https://github.com/ErHaWeb/ddev-typo3-deployer-pull/tree/v3.0.1#quick-start).

## Build from source

Install Xcode or the Xcode Command Line Tools with Swift 6.0 or later. From the repository root, run:

```sh
swift test
./build-app.sh
open "build/Localhost Manager.app"
```

See the [release guide](docs/releasing.md) to build and verify the GitHub release archive.

## Privacy

Localhost Manager keeps its service catalog and managed logs on your Mac under `~/Library/Application Support/Lokalhost Manager/`. Its Local Services view discovers and controls Docker containers through a local Unix socket. Localhost Manager does not collect telemetry. In DDEV mode, the installed DDEV CLI uses its own Docker connection and honors your DDEV analytics preference. Browser and Finder destinations open when you choose them.

Saved commands and service logs can contain credentials or other private data. Review them before sharing.

## Support

Support development on [Patreon](https://patreon.com/rupertgermann) or [Buy Me a Coffee](https://buymeacoffee.com/rupertgermann).

## License

Localhost Manager uses the [MIT license](LICENSE). Eric Harrer’s bundled TYPO3 Deployer Pull provider uses [GPL-2.0-or-later](Sources/LokalhostManager/Resources/ddev-typo3-deployer-pull-v3.0.1/LICENSE.txt).
