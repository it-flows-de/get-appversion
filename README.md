# get-appversion

Reads the current released version of applications from the version info of their official installer download and publishes it as a small JSON file (plus one text file per app). Other scripts and monitoring checks can read this file to know which version is current, without depending on a third-party source.

## How it works

For every app listed in the config, the script:

1. Asks the download server for the HTTP headers of the installer (no download) and compares `ETag`, `Last-Modified` and `Content-Length` with the values stored at the last run. Identical headers mean the same file, so nothing else is done. This keeps an hourly run cheap.
2. Otherwise downloads the installer into a temporary directory, optionally verifies its signature, and reads the version from the file with `exiftool`. Implausible results are rejected: no valid version, a different major version than expected, or a version lower than the one already published.
3. Writes the result atomically to `latest.json` (and to `<app>.txt`) in the output directory, so readers never see a half-written file.

If an app fails, its previous entry stays unchanged, including `checkedAt`. Readers can therefore tell from an old `checkedAt` that the reference is no longer fresh. The run ends with exit code 5 and without a marker file.

The script never executes a downloaded installer. It only reads its version info.

## Requirements

- Debian, bash 5, run as root (for example from cron)
- `curl`, `jq`, `exiftool` (package `libimage-exiftool-perl`), `flock` (package `util-linux`), `sha256sum`
- `osslsigncode`, only if the signature check (`APP_SIGNER`) is used
- A directory that a web server serves, writable for the executing user
- Outbound HTTPS access to the download URLs

## Installation

See [INSTALL.md](INSTALL.md).

## Configuration

Copy `get-appversion.config.example` to `get-appversion.config` and edit it. The example file documents every parameter. The config must have mode 660 and is never committed to git.

| Parameter | Meaning | Default |
|---|---|---|
| `OUTPUT_DIR` | Directory the results are published to (required) | none |
| `APPS` | Array of app names (required) | none |
| `APP_URL["name"]` | HTTPS URL of the official installer of an app (required) | none |
| `APP_MAJOR["name"]` | Expected major version, other majors are rejected | not set |
| `APP_SIGNER["name"]` | Text that must appear in the signer certificate | not set (no check) |
| `APP_VERSION_FIELD["name"]` | exiftool tag for this app | `VERSION_FIELD` |
| `VERSION_FIELD` | exiftool tag the version is read from | `ProductVersion` |
| `USER_AGENT` | User-Agent sent to the download server | curl default |
| `JSON_NAME` | File name of the combined result | `latest.json` |
| `WRITE_TXT` | Also write `<app>.txt` with only the version | `yes` |
| `OUTPUT_MODE` | Permissions of the published files | `644` |
| `HEAD_TIMEOUT`, `DOWNLOAD_TIMEOUT`, `MAX_DOWNLOAD_MB` | Request timeouts in seconds, maximum download size | `30`, `600`, `500` |

Path defaults:

| What | Default |
|---|---|
| Script directory | `/usr/local/scripts/get-appversion` |
| Config | `get-appversion.config` in the script directory |
| State file | `state.json` in the script directory |
| Log | `/var/log/get-appversion/get-appversion.log` (rotated by logrotate) |
| Marker file | `last-successful` in the script directory |
| Lock file | `/run/lock/get-appversion.lock` |

The web server must deliver the published JSON as `application/json` and not force a download.

## Usage

```
get-appversion.sh [--help] [--dry-run] [--app NAME]
```

| Option | Effect |
|---|---|
| `--help` | Show the usage text |
| `--dry-run` | Check and log, but write no output files, no state and no marker. The result is printed to stdout |
| `--app NAME` | Process only this app from the config |

## Output

`latest.json` in `OUTPUT_DIR`:

```json
{
  "schema": 1,
  "generatedAt": "2026-12-08T10:23:01Z",
  "apps": {
    "example": {
      "version": "1.2.3.0",
      "firstSeen": "2026-12-08T09:23:01Z",
      "checkedAt": "2026-12-08T10:23:01Z",
      "sha256": "..."
    }
  }
}
```

- `version`: exactly as read from the installer, usually four parts
- `firstSeen`: when this version was first seen; it stays while the version stays
- `checkedAt`: last successful check of this app
- `generatedAt`: last time the file was written

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | General error, for example a required tool is missing |
| 2 | Wrong option, or `--app` names an app that is not in `APPS` |
| 3 | Config problem: missing, wrong permissions, wrong `CONFIG_VERSION`, invalid value |
| 4 | Another instance is already running |
| 5 | At least one app failed, its previous result stays published |

## Monitoring

The marker file `last-successful` in the script directory is written only after a fully successful run, never on `--dry-run`. Let your RMM check its age and alarm when it is older than a few run intervals. Readers of `latest.json` can additionally check `checkedAt` of the app they use.
