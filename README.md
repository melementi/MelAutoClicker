# MelAutoClicker

A small, free auto clicker for Windows 11. Simple window, low CPU and memory use, no ads, no internet access.

![MelAutoClicker window](docs/images/screenshot.png)

## Install

**Easiest:** download `MelAutoClicker-Setup-1.2.1.exe` from the [Releases page](https://github.com/melementi/MelAutoClicker/releases) and run it.

- No admin rights needed. It installs for your user only.
- Windows may say "Windows protected your PC" because the file is not signed. Click **More info**, then **Run anyway**.
- To update, close MelAutoClicker and run the newer Setup file.

**Alternative (PowerShell):** paste this into PowerShell and press Enter:

```powershell
irm https://raw.githubusercontent.com/melementi/MelAutoClicker/main/install.ps1 | iex
```

It installs the latest release and adds a Start Menu shortcut.

## How to use

1. Open **MelAutoClicker** from the Start Menu.
2. Pick the mouse button, single or double click, and the delay between clicks.
3. Pick where to click:
   - **Cursor:** clicks wherever your mouse is.
   - **Fixed point:** clicks one saved spot on the screen.
   - **Sequence:** clicks a list of saved spots in order, then repeats.
4. Press **F6** to start. Press **F6** again to stop.

To save a spot for Fixed point or Sequence, move the mouse there and press **F7**.

## Hotkeys

| Key | What it does |
|-----|--------------|
| F6  | Start or stop clicking |
| F7  | Save the current mouse position as a click point |

Both work while other apps are in front. You can change them under **More options**.

## More options

Click **More options** in the window to set:

- **Start timer:** wait a few seconds before the first click (default 3 s).
- **Stop after:** a number of clicks or a number of seconds.
- **Random delay:** a different delay between a min and a max for each click.
- **Point delays (Sequence):** give a point its own delay. Points without one use the normal delay. The rate then shows the average over one pass.
- **Hold time:** how long each click holds the button down.
- **Jitter:** small random offset so clicks do not land on the exact same pixel.
- **Stop on mouse move:** moving the mouse yourself stops the run (on by default). This works only in Fixed point and Sequence modes. In Cursor mode, use the start/stop hotkey (F6 by default) to stop.

Hover over any field to see its allowed range. A field with a bad value turns red.

## Profiles

Save different setups as named profiles with the bar at the top of the window. Your settings are saved automatically when you close the window.

## Uninstall

- **Installed with Setup:** Settings > Apps > Installed apps > MelAutoClicker > Uninstall.
- **Installed with PowerShell:** run

  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\Programs\MelAutoClicker\uninstall.ps1"
  ```

  If you installed to a custom folder, run `uninstall.ps1` from that folder instead.

Both ask whether to also delete your saved profiles.

## Good to know

- It cannot click inside apps that run as administrator unless MelAutoClicker also runs as administrator.
- Do not use it in online games with anti-cheat. The clicks can be detected.
- Some games ignore very short clicks. Set **Hold time** to 10 to 30 ms if clicks are missed.

## For developers

- Run from a clone: double-click `MelAutoClicker.cmd`.
- `.\MelAutoClicker.ps1 -SelfTest` runs the built-in tests.
- `.\MelAutoClicker.ps1 -UiCheck` only checks that the window code compiles. `build.ps1` and CI run it too.
- `.\install.ps1` in a clone installs your local files instead of the latest release. Add `-Version vX.Y.Z` to install a release.
- `.\build.ps1` builds the Setup program into `dist\` (needs Inno Setup 6).
- To release: set the version in `installer\MelAutoClicker.iss` and in this README, then push a `vX.Y.Z` tag. GitHub Actions builds and publishes the release.

## License

MIT. See [LICENSE](LICENSE).
