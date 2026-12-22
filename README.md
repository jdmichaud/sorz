# sorz

sorz is Sega's Streets of Rage (Mega Drive, 1991) rewritten in Zig, for Linux, Windows and the
browser, played from your own copy of the ROM.

sorz add network play and AI co-op game.

<p align="center">
  <img src="docs/trailer.gif" width="640" alt="sorz: the title, the character select, then the
  eight rounds: faithful gameplay, 3 or 4 players, collaborative AI partners, multiplayer over the
  network">
</p>

## Starting the game

You need the ROM of the 1991 cartridge (512 KiB, SHA-256 `dd44f120…95c0`). Other versions are
refused.

```sh
sorz sor.md
```

`sorz --help` lists the options. To play with a second player over the network, choose
NETWORK PLAY in the menu, then START SERVER: the screen shows your address. The other player
chooses NETWORK PLAY too: your game appears under JOIN A GAME, and they choose it. The games are
found with UDP broadcasts on port 8000; on a network that blocks them, the other player runs
`sorz sor.md --join ws://YOUR-ADDRESS:8000` instead, or opens `http://YOUR-ADDRESS:8000` in a
browser.

To host network play on a Linux server, run the relay as a locked-down systemd service:
`tools/sorz-runner install sor.md`, then `tools/sorz-runner start|stop|uninstall`. Its `--help`
says what it restricts, as your service or, with `--system`, the system's.

## Building

You need Zig 0.17. The first build downloads SDL3, which it builds from source for Linux and
Windows alike.

```sh
zig build                          # sorz, sorz-agent and sorz-server, in zig-out/bin
zig build standalone -Drom=sor.md  # sorz-standalone: the ROM built in, no argument needed
zig build all                      # also the Windows programs and the browser build
zig build test
zig build portmaster -Dtarget=aarch64-linux-gnu -Doptimize=ReleaseFast
                                   # zig-out/portmaster/sorz.zip, for PortMaster's handhelds
```

Do not share `sorz-standalone`: it contains your ROM. Every build step is listed at the top
of `build.zig`.

## License

MIT (`LICENSE`). The YM2612 emulation (`src/shared/audio/chips/ym2612.zig`) is a
port of ymfm, under the BSD 3-Clause License; its notice is in that file. Streets of Rage belongs
to Sega, and none of its files are in this repository.
