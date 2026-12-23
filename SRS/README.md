# SRS database client installer

Scripts that download and install the database client components the Idira Secrets Rotation Service (SRS) needs to rotate database credentials. Run them on the SRS (Connector) server itself. Both Windows and Linux SRS servers are supported.

| Platform | Script |
|----------|--------|
| Windows  | [Install-SrsClients.ps1](Install-SrsClients.ps1) |
| Linux    | [install-srs-clients.sh](install-srs-clients.sh) |

## Supported clients

| Client | ID | Status |
|--------|----|--------|
| Oracle Database | `oracle` | Available |
| Microsoft SQL Server | `mssql` | Planned |
| MySQL | `mysql` | Planned |
| MariaDB | `mariadb` | Planned |
| PostgreSQL | `postgresql` | Planned |
| IBM Db2 | `db2` | Planned |
| MongoDB | `mongodb` | Planned |

## Usage

Run with no arguments to get a menu of clients to install, or name the clients up front to run non-interactively.

> [!WARNING]
> Piping a script from the internet straight into a shell runs whatever is served at that URL with administrative rights. It is convenient, but if you would rather review the script first, download it, read it, then run the local copy. Every vendor download the scripts make is checked against a pinned SHA256 checksum (or, for the Microsoft VC++ redistributable, its Authenticode signature) before it is installed.

### Windows

From an elevated (Run as Administrator) PowerShell session:

```powershell
# Interactive menu
irm https://raw.githubusercontent.com/mscott83/CloudNative-Idira/main/SRS/Install-SrsClients.ps1 | iex

# Non-interactive
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/mscott83/CloudNative-Idira/main/SRS/Install-SrsClients.ps1))) -Clients oracle -Yes

# Non-interactive, using environment variables instead of parameters
$env:SRS_CLIENTS = 'oracle'; $env:SRS_ASSUME_YES = 'true'
irm https://raw.githubusercontent.com/mscott83/CloudNative-Idira/main/SRS/Install-SrsClients.ps1 | iex
```

Parameters: `-Clients <id[,id]>`, `-All`, `-List`, `-Yes`, `-Force`, `-OracleRoot <path>` (default `C:\oracle`).

Works with Windows PowerShell 5.1 and PowerShell 7+.

### Linux

Run as your **normal user** (not with `sudo`). The script asks for your sudo password once you've made your choices.

```bash
# Interactive menu
curl -fsSL https://raw.githubusercontent.com/mscott83/CloudNative-Idira/main/SRS/install-srs-clients.sh | bash

# Non-interactive
curl -fsSL https://raw.githubusercontent.com/mscott83/CloudNative-Idira/main/SRS/install-srs-clients.sh | bash -s -- --clients oracle --yes

# Non-interactive, using environment variables instead of flags
curl -fsSL https://raw.githubusercontent.com/mscott83/CloudNative-Idira/main/SRS/install-srs-clients.sh | SRS_CLIENTS=oracle SRS_ASSUME_YES=true bash
```

Options: `--clients <id[,id]>`, `--all`, `--list`, `--yes`, `--force`, `--oracle-root <dir>` (default `/opt/oracle`), `--no-sudo`, `--version`. Run with `--help` for details.

Requires an x86_64 host with `apt`, `dnf`, `yum` or `zypper` (Debian/Ubuntu, RHEL and its derivatives, SLES).

**Why not `curl ... | sudo bash`?** Under sudo, the menu's keyboard input has to pass through sudo's pseudo-terminal. Some sudo versions, notably `sudo-rs` (the default on Ubuntu 25.10 and later), never deliver it, so the menu hangs after you make a choice. So the menu runs as your normal user, and the script then re-runs itself as root with `sudo`, passing your choices as flags. The root phase never needs typed input.

Running directly as root also works (for example from cloud-init or an existing root shell). With no terminal available, pass `--clients` or `SRS_CLIENTS`.

Both scripts are safe to re-run. Components that are already installed are skipped unless you pass `--force` / `-Force`.

## What gets installed

### Oracle

The SRS Oracle plugin connects over ODBC using the Oracle Instant Client ODBC driver.

| | Windows | Linux |
|---|---|---|
| Instant Client | 21.23 **32-bit** Basic + ODBC (the SRS plugin requires the 32-bit driver) | 21.24 x64 Basic + ODBC |
| Location | `C:\oracle\instantclient_21_23` | `/opt/oracle/instantclient_21_24` |
| Prerequisites | Visual C++ 2015-2022 redistributable (x86) | `unixODBC`, `libaio` |
| ODBC driver name | `Oracle in instantclient_21_23` | `Oracle in instantclient_21_24` |
| Registration | `odbc_install.exe`, Instant Client folder added to the machine `PATH` | `odbcinst` (system `odbcinst.ini`), folder added to `/etc/ld.so.conf.d` |

The Linux driver uses the same naming convention as Windows, so connection strings look the same on both platforms.

Once installed, set the connection string on the Oracle platform in Idira. Use `ConnectionCommand` for Windows Connectors and `ConnectionCommandLinux` for Linux Connectors. `ConnectionCommandLinux` needs Database Credentials Management Framework 20.4.0 or later. For example (Windows):

```
Driver={Oracle in instantclient_21_23};Dbq=//%ADDRESS%:%PORT%/%DATABASE%;Uid=%USER%;Pwd=%LOGONPASSWORD%;
```

If you use `tnsnames.ora`, put it in the Instant Client's `network\admin` folder. Reinstalling with `--force` / `-Force` keeps any files you've added there.

**Windows:** reboot the server after installing. Windows services only see changes to the machine `PATH` after a reboot, so until then the SRS service won't find the Oracle client. Test connections with the **32-bit** ODBC Data Source Administrator (`C:\Windows\SysWOW64\odbcad32.exe`).

**Linux:** on distributions that ship only `libaio.so.1t64` (Ubuntu 24.04+, Debian 13+), the script adds a `libaio.so.1` compatibility link next to it in the system library directory, as Oracle recommends.

To move to a newer Instant Client release, update the version, URLs and SHA256 values in the Oracle section of each script. The values are on Oracle's [Windows 32-bit](https://www.oracle.com/database/technologies/instant-client/microsoft-windows-32-downloads.html) and [Linux x86-64](https://www.oracle.com/database/technologies/instant-client/linux-x86-64-downloads.html) download pages.

## Testing

[tests/run-container-tests.sh](tests/run-container-tests.sh) runs the Linux installer end to end in fresh containers, using Podman (or Docker with `ENGINE=docker`). The targets are Ubuntu 22.04/24.04/26.04, Rocky Linux 8/9, AlmaLinux 10 and openSUSE Leap 15.6/16.0. It also tests the non-root → sudo path on Ubuntu 26.04 (sudo-rs) and Rocky 9.

For each target it:

1. Installs with the real script.
2. Checks the ODBC driver is registered.
3. Checks every library dependency resolves without `LD_LIBRARY_PATH`.
4. Loads the driver through unixODBC's `isql`, expecting an `ORA-` error because no database is listening.
5. Re-runs the installer to confirm it is idempotent.

```bash
SRS/tests/run-container-tests.sh          # full matrix
SRS/tests/run-container-tests.sh rocky    # only matching targets
```

Logs are written to `SRS/tests/logs/`. Run the matrix after changing the installer or adding a client.

## Adding a client

Each script has a client catalogue at the top.

- **Linux:** add the ID to `CLIENT_IDS`, `CLIENT_NAME` and `CLIENT_STATUS`, and write an `install_<id>` function.
- **Windows:** add an entry to `$ClientCatalogue` with an `Installer` function name, and write that function. It takes a `-WorkDir` parameter.

Set the status to `available` to make the client selectable.

## References

- [SRS Oracle Database plugin](https://docs.cyberark.com/privilege-cloud-secrets-rotation/latest/en/content/pasimp/oracledatabaseplugin.htm)
- [Supported databases (SIA)](https://docs.cyberark.com/access/latest/en/infrastructure/sas-db-connect/)
