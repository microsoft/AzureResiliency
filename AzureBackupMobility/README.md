# Start-AzBackupCrossRegionMove.ps1

Moves Azure VM backups (backup containers and their recovery points) from a Recovery Services vault to a vault in another region.

You provide the two vaults and the VM names. The script:

1. Checks both vaults. They must be in different regions.
2. Finds the backup container for each VM in the source vault.
3. Asks you to confirm. Use `-Force` to skip the prompt.
4. Runs **Prepare** on the source vault and checks that every VM passes validation.
5. Runs **Trigger** on the target vault to start the move.
6. Shows the move job for each VM. With `-WaitForCompletion`, it also waits until the jobs finish.

## Prerequisites

| Requirement | Details |
|---|---|
| PowerShell | Windows PowerShell 5.1 or PowerShell 7+ |
| Module | `Az.Accounts` (`Install-Module Az.Accounts -Scope CurrentUser`) |
| Sign-in | `Connect-AzAccount`. The script prompts you to sign in if you aren't signed in yet. |
| Permissions | **Backup Contributor** (or higher) on both vaults |
| Vaults | Target vault already exists, in a different region from the source vault |
| Workload | Azure VM backups (`AzureIaasVM`) |

## Usage

```powershell
.\Start-AzBackupCrossRegionMove.ps1 `
    -SourceVaultId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.RecoveryServices/vaults/<source-vault>" `
    -TargetVaultId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.RecoveryServices/vaults/<target-vault>" `
    -ContainerName "vm01","vm02" `
    -WaitForCompletion
```

To find a vault ID, open the vault in the Azure portal and go to **Properties** > **Resource ID**, or run `(Get-AzRecoveryServicesVault -Name <vault> -ResourceGroupName <rg>).ID`.

| Parameter | Required | Description |
|---|---|---|
| `-SourceVaultId` | Yes | Full resource ID of the vault to move from |
| `-TargetVaultId` | Yes | Full resource ID of the vault to move to |
| `-ContainerName` | Yes | One or more VM names, as shown under the vault's **Backup items**, or full container IDs |
| `-WaitForCompletion` | No | Wait until the move jobs finish |
| `-MaxWaitMinutes` | No | Maximum time to wait for each step, in minutes. Default 120 (5–1440). |
| `-Force` | No | Skip the confirmation prompt |
| `-LogPath` | No | Path of the log file. Default: `AzBackupMove-<timestamp>.log` in the current folder. |

## What to expect

- When you use `-WaitForCompletion`, the script prints the job status every minute. The move can take several hours. How long it takes depends on the recovery points being moved, so it cannot be sped up.
- During the move, the source vault automatically runs a **Disable Backup** job for each VM. This is expected.
- If you stop the script or it times out, the move **keeps running** in Azure. Check progress in the target vault under **Backup jobs**.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Move started (and, with `-WaitForCompletion`, finished as **Completed** or **CompletedWithWarnings**). Also returned when you cancel at the prompt (nothing is changed), or when `-MaxWaitMinutes` runs out (a warning is shown and the move keeps running). |
| 1 | An error occurred, or a move job ended as **Failed** or **Cancelled**. The log file shows the step, error codes and request IDs. |

## If something fails

- **Do not re-run the script after Prepare or Trigger has succeeded.** These steps are not retried automatically. Check **Backup jobs** in the target vault first.
- If validation fails, nothing was moved. Fix the reported issue and run the script again.
- Otherwise, contact Microsoft support and attach the **log file**. It contains the mobility request ID and the `x-ms-request-id` values.

## Security

- The token returned by Prepare stays in memory only. It is never printed or written to the log.
- The log contains only resource IDs, statuses and request IDs. It contains no credentials.
