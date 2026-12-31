# Satchel

A native Mac archive manager: look inside archives, take out only what you need, and change them without unpacking.
Needs macOS 13 or later.

## Install

1. In Terminal, install Apple's free Command Line Tools if you don't have them: `xcode-select --install`
2. Run `bash build.sh` from this folder. It builds Satchel, puts it in Applications and opens it.

## What it does

- Opens ZIP, 7z, RAR, TAR (gz, bz2, xz, zst), ISO, DMG, CAB, XAR, CPIO, DEB, RPM and more
- Edits ZIP, 7z, TAR and TAR.GZ/BZ2/XZ in place: add, delete, rename, new folder
- Creates ZIP, 7z, TAR, TAR.GZ, TAR.BZ2 and TAR.XZ, with AES-256 passwords and split parts for ZIP and 7z
- Preview pane (Space), search, sorting, drag in, drag out to Finder
- Convert between formats, test for damage, remove .DS_Store and other Mac-only files
- In Finder: right-click a file > Services > Compress with Satchel / Extract Here with Satchel

## Good to know

- Extracting never overwrites. A clash gets a number, such as "photos 2".
- Changes are made on a copy and swapped in at the end, so a failed or cancelled edit leaves the original as it was.
- Passwords are never saved. While 7-Zip runs, the password is visible to other programs running on your Mac account.
- RAR archives can be opened but not created or changed: only RAR's owner may make tools that create them.

## Code

- `Sources/SatchelCore`: archive logic, driving the 7-Zip command-line tool. `Tests` covers it (`swift test` needs full Xcode, and
  `SATCHEL_7ZZ` set to the path of `Resources/7zz`).
- `Sources/Satchel`: the Mac interface.

Satchel is an independent project, not connected with BetterZip.

Archive engine: [7-Zip](https://www.7-zip.org) 26.07 by Igor Pavlov, unmodified ([source](https://github.com/ip7z/7zip/tree/26.07)). See `Resources/7zz-License.txt`.
