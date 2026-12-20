# Streets of Rage

sorz, a modern port of Streets of Rage (Mega Drive, 1991): the original's game, with up to four
players, CPU partners and network play. It contains no part of the game: it reads your own ROM.

## Installation

Copy `sorz.zip` into PortMaster's `autoinstall` folder and start PortMaster, which installs it.

Then copy your own ROM of Streets of Rage into `ports/sorz/gamedata`: the 1991 cartridge's, a
512 KiB file (SHA-256 `dd44f120446654bb91c448762f3e0cd0d9b034f35d0e3266a4dc34402ada95c0`), not
zipped. Other versions are refused; `ports/sorz/log.txt` then says so.

## Playing

The handheld's buttons act as a Mega Drive pad's: A, B and C on the left, bottom and right face
buttons, START on Start. OPTIONS in the game menu leads to ADVANCED SETTINGS, where the buttons
can be changed. Select and Start together quit the game.

The settings and the replays go in `ports/sorz/conf/sorz`.

## Licenses

sorz is under the MIT license, SDL under the zlib license, and ymfm, whose YM2612 sorz ports,
under the BSD 3-Clause license (the `licenses` folder).
