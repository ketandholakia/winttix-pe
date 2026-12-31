# Windows Repair Kit

A bootable WinPE USB or ISO for a technician: boot a broken PC, run **Diagnose**,
and get the repairs that suit the Windows installed on it.

**Status: not yet proven on real hardware.** The scripts pass mocked tests and the
64-bit ISO builds and boots. Boot repair of a deleted and of a corrupt BCD has
passed on Windows 11 25H2 in a UEFI virtual machine. No other repair has been
tried on a real Windows installation. Work through
[docs/VM-Checklist.md](docs/VM-Checklist.md) before using it on a customer PC.

## What works on which Windows

| Repair (menu number) | 11 / 10 / 8.1 | 8 | 7 | XP / Vista | Server |
|---|---|---|---|---|---|
| Copy files (4), disk check (9), save logs (11) | yes | yes | yes | yes | yes |
| Rebuild boot files (5) | yes | yes | yes | no | no |
| Safe Mode (10) | yes | yes | yes | no | no |
| Undo pending update (6), remove update (7) | yes | 32-bit only | 32-bit only | no | no |
| System files (8): DISM and SFC | yes | 32-bit only | no | no | no |
| System files (8): SFC only | | 64-bit | yes | no | no |

BitLocker unlock (2) and storage drivers (3) do not depend on the Windows version.

- 32-bit Windows needs the **32-bit boot image** for options 6, 7 and 8.
- 64-bit Windows needs the **64-bit boot image** for options 6, 7 and 8.
- ARM64 Windows gets options 4, 9 and 11 only.

## Build it

### 1. Install the tools (64-bit build PC)

Install **Windows ADK 10.1.26100.9457** (tick *Deployment Tools*) and its matching
**Windows PE add-on**. They are two downloads:
https://learn.microsoft.com/windows-hardware/get-started/adk-install

9457 already includes the servicing fixes, so no extra patch is needed. Or
install both with winget:

```powershell
winget install -e --id Microsoft.WindowsADK --version 10.1.26100.9457 --override "/quiet /norestart /ceip off /features OptionId.DeploymentTools"
```

```powershell
winget install -e --id Microsoft.WindowsADK.WinPEAddon --version 10.1.26100.9457 --override "/quiet /norestart /ceip off /features OptionId.WindowsPreinstallationEnvironment"
```

Do **not** use ADK
10.1.28000.x, which is for Windows 11 26H1. The build stops if the WinPE image is
not build 26100. It does not check the exact ADK revision.

### 2. Build the 32-bit boot image (optional, on a separate VM)

On the VM, install the ADK and WinPE add-on for **Windows 10 version 2004**, the
last ones with 32-bit WinPE. Copy this folder to the VM, open PowerShell as
administrator in it, and run:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\Build-RepairMedia.ps1 -Architecture x86 -BootWimPath C:\Temp\boot_x86.wim
```

Copy `boot_x86.wim` to the build PC.

### 3. Build the media

Open PowerShell as administrator in this folder:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\Build-RepairMedia.ps1 -IsoPath C:\Temp\RepairKit.iso -X86BootWim C:\Temp\boot_x86.wim
```

```powershell
.\Build-RepairMedia.ps1 -UsbDrive E: -X86BootWim C:\Temp\boot_x86.wim
```

`-UsbDrive` **erases the whole USB disk**. It shows the model and size and asks
you to type ERASE right before wiping. Leave out `-X86BootWim` for 64-bit only
media.

| Option | Use |
|---|---|
| `-DriverPath D:\Drivers` | Build in extracted .inf drivers (Intel RST/VMD, network). Drivers must match the image being built. |
| `-ExtraTools D:\Portable` | Add your own portable programs, found at `X:\Tools`. |
| `-LegacyBcdboot D:\OldBcd` | Folder with `amd64\bcdboot.exe` (or `x86\`) from an older ADK, tried when newer ones fail. Must be Microsoft signed. |
| `-SecureBootCA 2023` | For PCs that reject the default media under Secure Boot. 64-bit build only. |
| `-WorkDir D:\Work` | Where to build (needs a few GB free). |

### How it boots

| Firmware | What starts |
|---|---|
| Legacy BIOS | Menu with 64-bit (default, 30 s) and 32-bit, if `-X86BootWim` was given |
| 64-bit UEFI | The 64-bit image |
| 32-bit UEFI | Nothing from this media. Make a separate stick (below) |

32-bit UEFI PCs need 32-bit boot files, and one stick cannot cleanly serve them
while keeping 64-bit UEFI on the 64-bit image. On the 2004 ADK VM, run:

```powershell
.\Build-RepairMedia.ps1 -Architecture x86 -UsbDrive E:
```

### The USB drive

Drives of 7 GB or more get two partitions:

- **REPAIR** (FAT32, 4 GB): boots the kit.
- **RESCUE** (NTFS): copied files, logs, boot backups and repair sources.

For system file repair, put ISO, WIM or ESD files in `RESCUE\Sources`. Extracted
ISOs work too, each in its own folder:

```
RESCUE\Sources\Win11-24H2-en-US.iso
RESCUE\Sources\Win10-22H2-de-DE\sources\install.wim
```

A source is used only if version, build, architecture, edition and language
match. Releases that share a base build (Windows 10 2004 to 22H2 all report
19041) cannot be told apart from the image; an exact build match is preferred and
a base match is shown with a warning.

## Use it

Boot the PC from the USB **in the same mode as its Windows** (normally UEFI) and
start with **1. Diagnose**. Diagnose does not repair or change anything.

| Symptom | Try |
|---|---|
| Disk reports poor health, clicking, very slow, read errors | **4** (copy files) before anything else |
| Disk not listed | **3** (load the storage driver), then check the BIOS and the disk |
| Drive locked by BitLocker | **2** (needs the 48-digit recovery key) |
| "No bootable device", "BOOTMGR is missing", "Operating system not found" | **5** |
| 0xc000000e, 0xc000000f, 0xc0000098, 0xc0000225, "BCD is missing" | **5** |
| Boot loop or stuck after an update | **6**, then **7** |
| Blue screen or crash during start | **9** (check only), then **8**, then **10** |
| Programs or Windows features broken, "corrupt system files" | **8** |
| Need Safe Mode to remove a driver or program | **10** |
| Windows XP or Vista will not start | **4**, then **9**. Boot repair is blocked on purpose |
| You need logs for later | **11** |

## Safety

- Diagnose changes nothing. Repairs ask before writing.
- The kit never formats or repartitions the PC's internal disks.
- Boot repair saves the boot files to `RESCUE\RepairKitBackup` first and puts them
  back if the repair fails.
- A disk that reports a problem triggers a warning before any repair.
- BitLocker recovery keys are never written to the log.
- There is no password reset or bypass.

## Known limits

**Not yet verified**

- Only the 64-bit ISO has been built and booted (QEMU, UEFI, Secure Boot off).
  USB, BIOS and 32-bit media have not been tried. Of the repairs, only rebuilding
  a missing or corrupt BCD on Windows 11 25H2 has been run.
- Whether WinPE can mount ISO files. If it cannot, use extracted folders.
- Whether `sfc.exe` works offline, especially on Windows 7. It is in the 64-bit
  boot image; the build warns if it is missing.
- Whether WinPE reports SMART failure prediction.
- The `/Source:esd:` form for ESD repair sources.
- How Windows 7's `bcdboot` chooses firmware type without `/f`.
- The BIOS boot menu starting the 2004 image from the newer boot manager.
- Which older `bcdboot` version suits which old Windows.
- Secure Boot with 32-bit media, which is signed with the 2011 certificate only.

**By design or missing**

- No ARM64 media. ARM64 Windows, including 26H1, gets file copy, disk check and logs.
- A missing EFI or boot partition is not created.
- A missing "active" flag on an MBR disk is reported, not set.
- Boot sectors are saved before being rewritten, but restoring them is manual.
- Volumes Windows PE gives no drive letter are not detected.
- Split images (`install.swm`) are not used as repair sources.
- File rescue copies `Users` (or `Documents and Settings`) only. Encrypted (EFS)
  files and online-only OneDrive files cannot be copied.
- Windows Server is not supported.
- WinPE mounts disks when it starts and may write file system metadata, even
  though the kit's Diagnose does not.
- No malware removal and no undelete.

Do not share the built ISO publicly: it contains Microsoft WinPE files under the
ADK licence. Share these scripts instead.

## Develop

```
Build-RepairMedia.ps1    build script
build\                   build helpers
payload\Repair.ps1       menu
payload\lib\             detection, support table, boot, sources, repairs
tests\                   Pester tests
```

Run the checks (no admin rights, no disks touched):

```powershell
.\tests\Invoke-Tests.ps1
```

They need Pester 5.5 or later and PSScriptAnalyzer; the script's header has the
install commands.
