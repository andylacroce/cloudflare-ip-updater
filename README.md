# Cloudflare IPv4 Updater for IIS

Keeps configured Cloudflare `A` records synchronized with the public IPv4 address visible from this Windows host. When the address changes, it updates Cloudflare first and then restarts the configured IIS services. It does not restart IIS when DNS is already current.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7
- An active IIS installation
- A Cloudflare API token with `Zone - DNS - Edit` for the target zone
- `cloudflared` is not required; the updater uses the Cloudflare REST API directly

## Setup

1. Copy `config.example.json` to `config.json`.
2. Set `ZoneName` to the Cloudflare zone and `RecordNames` to the exact A records used by the site. Include every hostname that should follow the public IP, such as `example.com` and `www.example.com`.
3. Put the replacement token in the `ApiToken` value in `config.json`. The background task runs as `SYSTEM`, so it cannot use your user environment variables. The token is never logged, but a plaintext token in `config.json` must not be committed or shared:

   ```powershell
   [Environment]::SetEnvironmentVariable('CF_API_TOKEN', 'paste-token-here', 'User')
   ```

   The environment-variable method is available only for interactive testing. `config.json` is excluded by `.gitignore`; do not commit it.

4. Test interactively:

   ```powershell
   .\Update-CloudflareDns.ps1
   ```

   To test authenticated Cloudflare writes without changing the IP or restarting IIS, use:

   ```powershell
   .\Update-CloudflareDns.ps1 -VerifyCloudflareWrite
   ```

   This writes each record to its current correct value and logs the result as a verified write.

   To test the IIS restart and readiness log without changing DNS, use `-VerifyIisRestart`. This briefly restarts the configured IIS service:

   ```powershell
   .\Update-CloudflareDns.ps1 -VerifyIisRestart
   ```

5. Install the recurring task from an elevated PowerShell window:

   ```powershell
   .\Install-CloudflareIpUpdater.ps1 -IntervalMinutes 60
   ```

The installer registers a hidden task as the built-in `SYSTEM` account, so it runs without an interactive desktop or visible console window. It uses the built-in Windows PowerShell executable path instead of relying on the Task Scheduler PATH. The task starts one minute after installation and repeats at the selected interval. Review `LogPath` after the first run; both normal results and errors are recorded there.

## Safety behavior

- The public address must parse as IPv4.
- The script requires exactly one matching active zone and exactly one matching A record.
- Cloudflare is updated before IIS is restarted.
- After an IP change, each configured IIS service is restarted and verified as `Running` before success is logged.
- Failed API calls or an IIS restart timeout stop the run and return a failure status.
- This installation keeps all runtime files in the project: logs are written to `logs\updater.log` and state is written to `state\state.json`. Both directories are created automatically and ignored by Git.

## Public repository checklist

Before pushing to GitHub, confirm that `config.json`, `logs\`, and `state\` are not staged:

```powershell
git status --short --ignored
git check-ignore -v config.json logs state
```

Only commit `config.example.json`; it contains no token. If a real token is ever committed or exposed, revoke it in Cloudflare and create a replacement.

## Removing the task

```powershell
Unregister-ScheduledTask -TaskName 'Cloudflare IPv4 DNS Updater' -Confirm:$false
```
