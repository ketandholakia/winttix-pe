# Hyper-V test checklist

Break a test VM on purpose, then repair it with the kit. Use **only throwaway
VMs**: several steps below destroy a Windows installation.

None of these steps has been run yet. Steps marked (UNVERIFIED) may not break
Windows the way described; note what really happens.

## 0. One-time setup (on the Hyper-V host, elevated PowerShell)

Build the ISO (see the README), including `-X86BootWim` for the BIOS tests.

Make a RESCUE disk with a Sources folder. This formats only the new VHD:

```powershell
New-Item -ItemType Directory -Path D:\VMs -Force
New-VHD -Path D:\VMs\rescue.vhdx -SizeBytes 40GB -Dynamic
$disk = Mount-VHD -Path D:\VMs\rescue.vhdx -Passthru | Get-Disk
Initialize-Disk -Number $disk.Number -PartitionStyle MBR
$part = New-Partition -DiskNumber $disk.Number -UseMaximumSize -AssignDriveLetter
Format-Volume -Partition $part -FileSystem NTFS -NewFileSystemLabel RESCUE
New-Item -ItemType Directory -Path "$($part.DriveLetter):\Sources"
```

Copy the Windows ISOs into that Sources folder, then detach it:

```powershell
Dismount-VHD -Path D:\VMs\rescue.vhdx
```

Create a VM. **Generation 2** is 64-bit UEFI, **Generation 1** is legacy BIOS.

```powershell
New-VM -Name rk-test -Generation 2 -MemoryStartupBytes 4GB -NewVHDPath D:\VMs\rk-test.vhdx -NewVHDSizeBytes 64GB
```

Attach the Windows ISO, install Windows, then for each test:

```powershell
Checkpoint-VM -Name rk-test -SnapshotName healthy
```

```powershell
Add-VMHardDiskDrive -VMName rk-test -Path D:\VMs\rescue.vhdx
```

Point the DVD drive at the kit ISO and boot it (Gen 2: put the DVD first with
`Set-VMFirmware -VMName rk-test -FirstBootDevice (Get-VMDvdDrive -VMName rk-test)`).
To start over:

```powershell
Restore-VMCheckpoint -VMName rk-test -Name healthy -Confirm:$false
```

### QEMU instead of Hyper-V

To check only that the ISO boots (UEFI):

```powershell
& "$env:ProgramFiles\qemu\qemu-system-x86_64.exe" -machine q35 -cpu max -m 4096 -smp 4 -accel "tcg,thread=multi" -drive "if=pflash,format=raw,readonly=on,file=C:\Program Files\qemu\share\edk2-x86_64-code.fd" -cdrom C:\Temp\RepairKit.iso -boot d
```

Keep `-cpu max`: with QEMU's default CPU the VM restarted instead of starting
Windows PE. `-accel whpx` hung at the firmware logo on the PC used to test.
Software emulation is slow: a few minutes to the kit menu, and more than an hour
for the first boot of a new Windows 11 disk.

With a disk attached, put the ISO first with `bootindex`, or the disk may start
instead:

```powershell
-drive "file=D:\VMs\test.qcow2,format=qcow2,if=none,id=hd0" -device "ide-hd,drive=hd0,bus=ide.0,bootindex=1" -drive "file=C:\Temp\RepairKit.iso,media=cdrom,if=none,id=cd0" -device "ide-cd,drive=cd0,bus=ide.1,bootindex=0"
```

## 1. Which VMs to test

| Windows | Generation | Boot image | Notes |
|---|---|---|---|
| 11 24H2 | 2 | 64-bit | needs vTPM |
| 11 25H2 | 2 | 64-bit | release must show 25H2, not 24H2 |
| 11 26H2 | 2 | 64-bit | release must show 26H2 |
| 11 older (23H2) | 2 | 64-bit | |
| 10 22H2 x64 | 2 and 1 | 64-bit | |
| 10 22H2 x86 | 1 | 32-bit and 64-bit | |
| 8.1 x64 | 2 | 64-bit | |
| 8.1 x86 | 1 | 32-bit | |
| 8 x64 | 1 | 64-bit | SFC only |
| 7 SP1 x64 | 1 | 64-bit | SFC only |
| 7 SP1 x86 | 1 | 32-bit | SFC only; DISM for updates |
| Vista | 1 | 32-bit or 64-bit | must be blocked |
| XP SP3 | 1 | 32-bit or 64-bit | must be blocked |

Not testable in Hyper-V: 32-bit UEFI, a failing disk, a missing RST/VMD driver,
and probably Windows 7 in UEFI mode (Generation 2 does not list it as a
supported guest). Use real hardware for those.

## 2. First boot of the kit (do this before anything else)

- [ ] Gen 2: the 64-bit image starts, with no menu.
- [ ] Gen 1: a menu offers 64-bit and 32-bit; each starts.
- [ ] Gen 2 with Secure Boot on: starts.
- [ ] The kit menu appears and shows "Found: Windows ..." with the right release.
- [ ] Option 1 shows no error. Save its output (option 11).
- [ ] In option C: `where sfc.exe bcdboot.exe bcdedit.exe` finds all three.
- [ ] In option C: `bcdedit /store <boot partition BCD copy> /enum all /v` output
      contains `identifier`, `osdevice` and `path` lines. The kit reads these.
- [ ] In option C, powershell: `Get-CimInstance -Namespace root\wmi -ClassName MSStorageDriver_FailurePredictStatus`
      (note whether WinPE supports it; Hyper-V disks may report nothing).
- [ ] In option C, powershell: `Mount-DiskImage -ImagePath <RESCUE>\Sources\<file>.iso`
      (note whether it works).

## 3. Finding the drive letters (in the kit, option C)

```
diskpart
list volume
select volume <number of the FAT32 EFI volume, or the small active NTFS volume>
assign letter=S
exit
```

Windows is the large NTFS volume; its letter may not be C:. The steps below use
`C:` for Windows and `S:` for the boot partition. Check before typing.

## 4. Break and repair

For each, restore the checkpoint first. **Pass** means Diagnose names the
problem, the repair succeeds, and Windows starts without the kit.

### 4.1 Missing BCD (option 5)

UEFI:

```
attrib -s -h -r S:\EFI\Microsoft\Boot\BCD
del S:\EFI\Microsoft\Boot\BCD
```

BIOS: the same two commands on `S:\Boot\BCD`.

- [ ] Diagnose: "BCD is missing". [ ] Option 5 repairs. [ ] Windows starts.

### 4.2 Corrupt BCD (option 5)

```
attrib -s -h -r S:\EFI\Microsoft\Boot\BCD
echo junk> S:\EFI\Microsoft\Boot\BCD
```

- [ ] Diagnose: "BCD is damaged". [ ] Option 5 asks before setting it aside.
- [ ] Windows starts. [ ] `RESCUE\RepairKitBackup` holds the old files.

### 4.3 Missing boot manager (option 5)

UEFI: `attrib -s -h -r S:\EFI\Microsoft\Boot\bootmgfw.efi` then `del` it.
BIOS: `attrib -s -h -r S:\bootmgr` then `del` it.

- [ ] Option 5 repairs. [ ] Windows starts.

### 4.4 Wrong boot sector (BIOS only, option 5)

```
X:\RepairKit\bootsect.exe /nt52 S: /force
```

- [ ] Windows fails with "NTLDR is missing" or similar.
- [ ] Option 5, answering yes to the boot sector question, repairs it.
- [ ] `mbr.bin` and `vbr.bin` are in the backup folder.

### 4.5 A repair that fails must not make things worse

Delete `bootmgfw.efi` as in 4.3, **then** fill the boot partition (the other way
round, deleting it frees enough room for the repair to work). Keep a copy of the
BCD in memory to compare with:

```
fsutil volume diskfree S:
fsutil file createnew S:\fill.bin <free bytes>
xcopy /h /y S:\EFI\Microsoft\Boot\BCD X:\before\
```

Run option 5, then compare in PowerShell (Windows PE has no `fc` or `certutil`):
`Get-FileHash S:\EFI\Microsoft\Boot\BCD,X:\before\BCD`.

- [ ] It reports failure. [ ] The BCD is still there and unchanged.
- [ ] It says the BCD is probably not the cause.
- [ ] Windows Recovery Environment is not listed as another system.
- [ ] Delete `S:\fill.bin` afterwards.

### 4.6 Damaged system file (option 8)

In the healthy guest first, confirm the file is protected:
`sfc /verifyfile=C:\Windows\System32\msinfo32.exe`. Then in the kit:

```
takeown /f C:\Windows\System32\msinfo32.exe
icacls C:\Windows\System32\msinfo32.exe /grant *S-1-5-32-544:F
del C:\Windows\System32\msinfo32.exe
```

- [ ] Option 8 picks the right source automatically and says which.
- [ ] The file is back. [ ] `RepairKitScratch` is gone from the Windows drive.
- [ ] With only a wrong-language or wrong-edition source: it says none matches.
- [ ] With an ISO, and again with the same ISO extracted to a folder.

### 4.7 Damaged component store (option 8, UNVERIFIED)

Rename one file inside the `C:\Windows\WinSxS\*msinfo32*` folder (take ownership
as in 4.6), and delete the System32 copy too.

- [ ] DISM reports corruption and repairs it from the source.

### 4.8 Half-installed update (option 6, UNVERIFIED)

In the guest, add a cumulative update and cut the power before the restart:

```
dism /online /add-package /packagepath:<update.msu> /norestart
```

```powershell
Stop-VM -Name rk-test -TurnOff
```

- [ ] Diagnose mentions a partly installed update. [ ] Option 6 works.

### 4.9 Remove an update (option 7)

- [ ] The list shows recent updates. [ ] Removing one works and Windows starts.

### 4.10 Disk check (option 9)

In the guest: `fsutil dirty set C:`, shut down, boot the kit.

- [ ] "Check only" changes nothing. [ ] "Fix" runs and Windows starts.

### 4.11 Safe Mode (option 10)

- [ ] ON: Windows starts in Safe Mode. [ ] OFF: it starts normally.

### 4.12 BitLocker (option 2)

In the guest, turn on BitLocker (Gen 2 with vTPM) and write down the recovery key.

- [ ] Diagnose says the drive is locked. [ ] A mistyped key is refused.
- [ ] The right key unlocks. [ ] Saved logs (option 11) do not contain the key.
- [ ] Option 5 then works on the unlocked drive.

### 4.13 Dual boot

Install a second Windows on a second partition of the same disk.

- [ ] Both are listed with correct releases.
- [ ] Option 10 changes only the chosen one.
- [ ] Option 5 lists the other system before continuing, and both still start.

### 4.14 Boot partition on another disk

Add a second virtual disk before installing, and make Windows put its boot
partition there (create the EFI partition on disk 0 and Windows on disk 1 in
Setup). (UNVERIFIED: Setup may choose differently.)

- [ ] Diagnose checks the other disk and says so.
- [ ] Option 5 asks before using it.

### 4.15 XP and Vista

- [ ] Options 5, 6, 7, 8 and 10 are marked "not available" and refuse to run.
- [ ] Option 4 copies `Documents and Settings` (XP) or `Users` (Vista).
- [ ] Option 9 runs.
- [ ] The guest still starts exactly as before (nothing was changed).

### 4.16 Diagnose changes nothing

Before booting the kit, note in the guest the date of the BCD and
`C:\Windows\Logs\CBS\CBS.log`. Run option 1 only, then restart.

- [ ] Both dates are unchanged. [ ] No new folders on C:.

## 5. Results

| Windows | Mode | Tests passed | Tests failed (what happened) | Date |
|---|---|---|---|---|
| 11 25H2 Pro (26200.8457) | UEFI, QEMU | 2 (release shown), 4.1 (missing BCD), 4.2 (corrupt BCD), 4.5 (failed repair leaves BCD unchanged) | none. 4.5 showed two misleading warnings, fixed afterwards and not yet rerun in a VM | 2026-12-31 |
