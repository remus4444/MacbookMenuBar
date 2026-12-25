# MacbookMenuBar

A repository for custom menu bar modules used for my macbook.

## MenuStats: Silk Wave

Live system stats in the macOS menu bar, with glowing graphs and frosted glass dropdowns
inspired by the PS3 and PSP menus.

![Silk Wave menu bar displays above the CPU, network and battery dropdowns](docs/silk-wave.png)

*Drawn with the app's own code and sample readings. The background and blur are simulated, and the menu bar strip is enlarged.*

### Displays

Each display has a two-minute graph. Click one for a larger graph, details and the top five apps.

| Display | In the menu bar | Top apps ranked by |
|---|---|---|
| CPU | % used | CPU |
| Memory | % used | Memory |
| GPU | % used | GPU time, if the graphics driver reports it |
| Network | Download and upload speed | Network |
| Temperatures | CPU (red) and GPU (cyan), in °C | No list |
| Battery | SoC and power draw | Energy impact |

- Click the icons along the top of a dropdown to switch between displays.
- Hold ⌘ and drag a display to move it along the menu bar.
- Turn on **Open at login** in any dropdown to start the app with your Mac.

### Install

You need an Intel Mac on macOS 13 or later, because the temperature sensors use Intel names,
and Apple's Command Line Tools (`xcode-select --install`).

```
git clone https://github.com/remus4444/MacbookMenuBar.git
cd MacbookMenuBar
./build.sh
```

This builds `MenuStats.app`, puts it in `~/Applications` and opens it.
To update, run `git pull && ./build.sh`.

### Customize

These settings are at the top of `MenuStats.swift`. Run `./build.sh` again after changing one.

| Setting | Default | What it does |
|---|---|---|
| `updateInterval` | 2 | Seconds between readings |
| `historyLength` | 60 | Readings kept per graph |
| `miniGraphWidth` | 34 | Width of the menu bar graphs, in points |
| `appLimit` | 5 | Apps listed in each dropdown |
| `temperatureRange` | 30...100 | Temperature graph scale, in °C |
| `palette` | R, G, B, C, Y, M | Graph colors |

Dropdown colors, fonts and text sizes are in `Theme`, further down the same file.
To make the dropdowns more or less see-through, change the last number in `Theme.tint` (0 is clearest, 1 is solid).

### Good to know

- **Power draw** is what the whole Mac is using, so it also works while plugged in.
- **Energy impact** is macOS's own score for how much power an app uses. It isn't in watts.
- The dropdowns are frosted glass. They turn solid if **Reduce transparency** is on in System Settings → Accessibility → Display.
- A **–** means your Mac doesn't provide that reading.

## License

[GPL-3.0](LICENSE)
