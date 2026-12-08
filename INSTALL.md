# Installation: get-appversion

Step-by-step installation on Debian. All commands run in **one terminal session** as a normal user (not root); `sudo` is used where root is needed. The variables from step 0 and the config from step 3 are only valid in this session: after closing the terminal, repeat step 0 and the `source` line from step 3.

The script runs as root from cron and writes its result into a directory served by a web server. It needs no secrets file.

## 0. Variables

```bash
SCRIPT_HOME=/usr/local/scripts
SCRIPT_NAME=get-appversion
SCRIPT_DIR="${SCRIPT_HOME}/${SCRIPT_NAME}"
CONFIG_FILE="${SCRIPT_DIR}/${SCRIPT_NAME}.config"
echo "${SCRIPT_DIR}"
```

## 1. Prerequisites

```bash
sudo apt install -y git curl jq libimage-exiftool-perl util-linux
```

Optional, only if you want to verify the installer signature (`APP_SIGNER` in the config):

```bash
sudo apt install -y osslsigncode
```

For the release path in step 2 the file `/etc/get-scriptupdate/allowed_signers` must exist, as described in your internal howtos.

## 2. Script directory and files

The base directory belongs to your normal user, so no `sudo` is needed below it. Note that a script run by root from a directory that other users can write to is a risk: do not give other users write access to it.

```bash
sudo mkdir -p "${SCRIPT_HOME}"
sudo chown "$USER": "${SCRIPT_HOME}"
```

**Release path** (use this once a release tag exists): clone the repository and check out the newest release tag, but only if its signature is valid.

```bash
git clone "https://github.com/it-flows-de/${SCRIPT_NAME}.git" "${SCRIPT_DIR}"
cd "${SCRIPT_DIR}"
TAG="$(git tag --list 'v*' --sort=-v:refname | head -n 1)"
echo "Installing ${TAG}"
git -c gpg.ssh.allowedSignersFile=/etc/get-scriptupdate/allowed_signers verify-tag "${TAG}" && git checkout "${TAG}"
```

**Development path** (only before the first release): create the files and copy the contents in with your editor.

```bash
mkdir -p "${SCRIPT_DIR}"
cd "${SCRIPT_DIR}"
touch get-appversion.sh get-appversion.config.example
chmod 755 get-appversion.sh
```

After the first release the directory is converted once to a git clone, as described in your internal howtos.

## 3. Config

```bash
cd "${SCRIPT_DIR}"
cp get-appversion.config.example get-appversion.config
vi get-appversion.config
chmod 660 get-appversion.config
```

Set at least `OUTPUT_DIR`, `APPS` and `APP_URL` (see the comments in the file). Then load the config into your session and check the values. The `declare` line is needed because the per-app settings are associative arrays.

```bash
declare -A APP_URL APP_MAJOR APP_SIGNER APP_VERSION_FIELD
source "${CONFIG_FILE}"
echo "OUTPUT_DIR=${OUTPUT_DIR}"
echo "APPS=${APPS[*]}"
for a in "${APPS[@]}"; do echo "${a} -> ${APP_URL[${a}]} (major: ${APP_MAJOR[${a}]:-any})"; done
echo "LOG_FILE=${LOG_FILE}"
echo "MARKER_FILE=${MARKER_FILE}"
```

An empty value means a variable is missing in the config.

## 4. Directories

`OUTPUT_DIR` must be on the volume your web server serves. Check that its parent is on the expected device, then create the directories. The script does not create them.

```bash
findmnt -T "${OUTPUT_DIR%/*}"
sudo mkdir -p "${OUTPUT_DIR}"
sudo mkdir -p "$(dirname "${LOG_FILE}")"
```

## 5. Secrets

This script has no secrets file.

## 6. logrotate

Daily rotation, keeping 30 logs (adjust `rotate` to your needs):

```bash
sudo tee "/etc/logrotate.d/${SCRIPT_NAME}" > /dev/null <<EOF
${LOG_FILE} {
    daily
    rotate 30
    compress
    delaycompress
    missingok
    notifempty
    create 660 root adm
}
EOF
sudo chown root:root "/etc/logrotate.d/${SCRIPT_NAME}"
sudo chmod 644 "/etc/logrotate.d/${SCRIPT_NAME}"
sudo logrotate -d "/etc/logrotate.d/${SCRIPT_NAME}"
```

## 7. Test

```bash
# Help
"${SCRIPT_DIR}/${SCRIPT_NAME}.sh" --help

# Dry run: downloads the installer once, writes nothing, prints the result
sudo "${SCRIPT_DIR}/${SCRIPT_NAME}.sh" --dry-run
sudo tail -n 20 "${LOG_FILE}"

# Real run
sudo "${SCRIPT_DIR}/${SCRIPT_NAME}.sh"
echo "exit code: $?"
sudo tail -n 20 "${LOG_FILE}"
cat "${OUTPUT_DIR}/latest.json"
cat "${MARKER_FILE}"

# Second run: the log must say "unchanged ... no download"
sudo "${SCRIPT_DIR}/${SCRIPT_NAME}.sh"
sudo tail -n 5 "${LOG_FILE}"

# Error case: an app that is not in the config must give exit code 2
sudo "${SCRIPT_DIR}/${SCRIPT_NAME}.sh" --app does-not-exist; echo "exit code: $?"
```

Check that the result is reachable over HTTP (replace the URL with the public URL of `OUTPUT_DIR`). The response must be the JSON file, not a web page, and must not come from a stale cache:

```bash
curl -sI https://www.example.com/downloads/latest.json | head -n 5
curl -s https://www.example.com/downloads/latest.json | jq .
```

## 8. Cron

The script runs hourly as root. The output redirect catches errors that happen before the config is loaded, so they also land in the log. The path is therefore in the cron line and in the config.

```bash
( sudo crontab -l 2>/dev/null; echo "23 * * * * ${SCRIPT_DIR}/${SCRIPT_NAME}.sh >> ${LOG_FILE} 2>&1" ) | sudo crontab -
sudo crontab -l
```

An hourly job cannot avoid the time around midnight, when logrotate runs. This is harmless: every log line is appended separately, a run at that moment may at worst be split across the old and the new file.

## 9. Monitoring

The marker file `last-successful` in the script directory is only written after a fully successful run, never on `--dry-run`. In your RMM, add a check on the age of `${MARKER_FILE}` (print the full path with `echo "${MARKER_FILE}"`) and alarm when it is older than a few run intervals, for example 3 hours.

## Using the result

`latest.json` in `OUTPUT_DIR`:

```json
{
  "schema": 1,
  "generatedAt": "2026-12-08T10:23:01Z",
  "apps": {
    "<app>": {
      "version": "1.2.3.0",
      "firstSeen": "2026-12-08T09:23:01Z",
      "checkedAt": "2026-12-08T10:23:01Z",
      "sha256": "..."
    }
  }
}
```

- `version`: exactly as read from the installer, usually four parts.
- `firstSeen`: when this version was first seen by the script (it stays while the version stays).
- `checkedAt`: last successful check of this app. If it gets old, the check for this app is failing.
- `generatedAt`: last time the file was written.

Per app there is also a plain `<app>.txt` with only the version. From any system:

```bash
curl -fsS https://www.example.com/downloads/latest.json | jq -r '.apps["<app>"].version'
curl -fsS https://www.example.com/downloads/<app>.txt
```

## Troubleshooting

| Exit code | Meaning | What to do |
|---|---|---|
| 0 | Success | - |
| 1 | General error (for example a required tool is missing) | Read the last lines of the log |
| 2 | Wrong option, or `--app` names an app that is not in `APPS` | Check the call |
| 3 | Config problem: missing, wrong permissions (660), wrong `CONFIG_VERSION`, bad value, `OUTPUT_DIR` missing or not writable | The log line names the problem |
| 4 | Another instance is running | Wait; if it keeps happening, check for a hanging run |
| 5 | At least one app failed (download, signature, version check, or a version lower than the published one) | See the `ERROR` line of that app; the previous result stays published |

Other things to know:

- **No `etag`, `last-modified` or `content-length` from the server:** the script logs a warning and downloads the installer on every run. Lower the cron frequency in that case.
- **A version lower than the published one is rejected.** If the vendor really withdrew a release, delete the state file (`STATE_FILE`) once to reset.
- **Starting over:** deleting the state file only restarts the first-seen time of each app.
