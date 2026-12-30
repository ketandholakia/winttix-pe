# Windows Repair Kit

Bootable WinPE USB/ISO with a menu for repairing Windows 10/11 (64-bit) PCs that will not start.

## Build it (on a working 64-bit Windows PC)

1. Install the **Windows ADK** (tick *Deployment Tools*) and the matching **Windows PE add-on**. They are two separate downloads:
   https://learn.microsoft.com/windows-hardware/get-started/adk-install
2. Extract this zip and open **PowerShell as administrator** in the folder.
3. Allow the script in this window, then build:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\Build-RepairMedia.ps1 -IsoPath C:\Temp\RepairKit.iso     # test this in a VM first
.\Build-RepairMedia.ps1 -UsbDrive E:                       # ERASES the whole USB disk, asks first
```

On USB drives of 7 GB or more you also get a second partition, RESCUE, for copied files and logs.

| Option | Use |
|---|---|
| `-DriverPath D:\Drivers` | Build in extracted .inf drivers. Needed when the internal disk is invisible (Intel RST/VMD). |
| `-ExtraTools D:\Portable` | Add your own portable 64-bit programs, found at `X:\Tools` after booting. |
| `-SecureBootCA 2023` | Use if a PC refuses the default USB with a Secure Boot error. Needs ADK 10.1.26100.2454 or later. |

## Use it

Boot the PC from the USB (in the same mode as Windows, normally UEFI) and start with **1. Diagnose**.

| Symptom | Try |
|---|---|
| Disk reports a problem | 4 (copy files) before anything else |
| "No bootable device", BCD errors, 0xc000000e / 0xc000000f | 5 |
| Boot loop after an update | 6, then 7 |
| Blue screen or crashes at start | 9, then 8, then 10 (Safe Mode) |
| Disk not listed | 3 |
| Drive locked | 2 |

## Good to know

- Before option 5 changes anything, the old BCD is saved to `\RepairKitBackup` on the Windows drive.
- Option 8 works best with a Windows setup USB of the same release and language plugged in.
- It does not create partitions, recover deleted files, or remove malware or passwords.
- ARM64 PCs are not supported.
- Do not share the built ISO publicly: it contains Microsoft WinPE files under the ADK licence. Share these scripts instead.
