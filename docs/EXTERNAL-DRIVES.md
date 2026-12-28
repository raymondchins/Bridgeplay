# Windows games on an exFAT drive

Bridgeplay is tested with Steam libraries on APFS. Each game has a Wine prefix next to it, and a prefix
uses symbolic links, which exFAT and FAT don't have. On such a drive the game stops with
"This library can't hold the prefix".

If you can erase the drive, format it as APFS in Disk Utility. This deletes everything on it, so
first quit your games and Steam, copy what you want to keep to another disk, including game folders,
`steamapps/compatdata` and local saves, and check the copy.

If you can't erase it, for example because you also use it on a Windows PC, keep the drive as it
is and put an APFS disk image on it.

## Set it up

1. Create the image. Replace `MyDrive` with your drive's name. `300g` is the most it can hold;
   the file starts small and grows as you install games. That space isn't reserved, so keep enough
   free space on the exFAT drive for games to install and update.

   ```sh
   hdiutil create -type SPARSEBUNDLE -fs APFS -size 300g -volname "Windows Games" "/Volumes/MyDrive/Windows Games.sparsebundle"
   ```

2. Double-click `Windows Games.sparsebundle` in Finder to open it.
3. In Steam, open Settings › Storage, add a drive and choose `Windows Games`.
4. Install your Windows games in that library.

Before you move a game you already have to the new library, back up its local saves. The move can leave
saves and third-party launcher sign-ins behind, and Steam Cloud can then restore an older save.

## Each time you play

- Open the image before you start Steam.
- When you finish, quit Steam, eject `Windows Games`, then eject the drive. Unplugging the drive
  while the image is open can damage it, along with the games and saves inside.
