# Leonida Maps

A navigation app for the in-game phone in GTA VI, made for getting around by public transport. Set a waypoint, open the
app, and compare buses, trains, walking, cycling and driving, with arrival times on the game clock.

![A red walking route on the 3D map, going up an elevator to the roof of a tower](docs/images/elevator-route.jpg)

*A walking route that takes the elevator to the top of a tower.*

| Compare ways to go | Follow the trip | See the line on the map |
|---|---|---|
| ![Picks page comparing transit, driving, cycling and walking](docs/images/picks.jpg) | ![Transit page with every step of a trip](docs/images/transit.jpg) | ![Map with a green transit line and a red walking line](docs/images/transit-line.jpg) |

Times are in game time. The game clock runs up to three times faster at night, so the same trip shows more minutes then.

**Best used in Vice City**, which has the richest public transport in Leonida.

## Why I made this

GTA VI has a wonderful public transport system: city buses, light rail, trains and coaches that really run across
Leonida. Yet most of us hardly ever use it. It is hard to know which line to take, when it comes, or even how to find the
right platform.

Leonida Maps is my attempt to change that. It tells you when the next bus or train arrives, leads you to the right
platform, even inside a station you have never been to, and works out a sensible way to make the whole trip. I hope it
gives you a reason to leave the car behind and see Leonida from a train window.

## Features

### Public transport

- **Live arrival times.** Predictions come from where the vehicles really are, not from a timetable. In my tests the
  median error for buses was about 0.6 real minutes when the bus was 2 to 5 minutes away, and about 1 minute when it was
  5 to 10 minutes away.
- **The whole trip, not just the ride.** Plans cover buses, trains and coaches, with up to one transfer, the fare, and the
  time spent walking, waiting and riding. Bus and train rides appear on the map as a green line before you leave.
- **Guidance on the way.** Messages on your phone tell you when your vehicle is here, when to get off, and when you are on
  the wrong line or have missed your stop.
- **Already on board?** Open the app on a moving bus or train and it plans from there.

### Walking in 3D

- **Lines that know about height.** The red line follows pavements, footbridges, stairs and platforms, indoors as well as
  outdoors, so it can lead you through an unfamiliar station to the correct platform.
- **Elevators.** Routes can use more than 450 elevators, even one tower's down and another's up. When you step in, the app
  tells you which floor to choose.

### Bikes, scooters and your own car

- **Rentals.** Find a parked Lombike or electric scooter nearby, see the price, and follow the line to it.
- **Combined trips.** Ride to the station, or from the last stop to your destination. You can also drive your own car to
  the station and take the train from there.

### Choosing a way to go

- **Picks.** An algorithm compares walking, cycling, driving and public transport. It weighs time, cost, transfers and how
  far you have to walk, and leans towards public transport, because that is the point of this mod.
- **It learns from you.** Estimates adapt to how fast you walk and drive, and are remembered between sessions.
- **You decide.** The app suggests, but never switches your route by itself.

### Languages

The app follows the language of the game, and changes with it while you play. There is nothing to set.

- English, French, German, Italian, Polish, Portuguese (Brazil), Russian, Spanish (Spain), Spanish (Mexico)
- Simplified Chinese, Traditional Chinese, Japanese, Korean

Stops, lines and elevator floors use the game's own translations wherever it has them, so they match the signs you see.
The other text was translated by Claude Code. If something reads wrong in your language, please open an issue.

## How to use

1. **Set a destination.** Put a waypoint on the map, or open **Leonida Maps** on the phone and select "Where to?".
2. **Choose a way to go.** The Picks page compares them all. Select one to start; the other pages show the details.
3. **Follow the line.** Red leads you on foot, or by bike or car to a station. Green shows the bus or train ride. If you
   drive or cycle the whole way, follow the game's own route.
4. **Put the phone away.** Messages tell you when to get on, where to get off and which elevator floor to choose.

You can change your mind on the Picks page at any time, or select "End route" to stop.

## Requirements

- GTA VI build 1.0.2.1
- [VISE](https://github.com/letilav0/VISE) 1.2.1

Tested with the Xbox Series version of the game, started through VODKA 0.9.2. Other versions are untested.

## Installation

1. Close the game.
2. Download `Leonida-Maps-vX.Y.Z.zip` from the [latest release](https://github.com/Luxbit666/Leonida-Maps/releases/latest).
3. Extract it into the folder of your VISE runner, where `scripts/` and `plugins/` already are. It adds:

   ```text
   plugins/lmaps_gps.asi
   scripts/leonida_maps.luau
   scripts/leonida_maps/
   scripts/lib/lmaps_*.luau
   ```

4. Start the game. **Leonida Maps** appears on the phone's home screen.

Without the plugin the app still opens, but walking and transit lines are not drawn, and there are no live vehicle
positions or nearby rentals.

To update, extract the new version over the old one. To uninstall, delete the files listed above and
`scripts/.data/leonida_maps.json`, which stores your learned speeds.

### Building the plugin

Only needed if you want to change it. You need MinGW-w64 GCC and `vise.h` from the VISE repository (`sdk/include`).

```bash
cd plugin
gcc -std=c11 -O2 -Wall -Wextra -shared -static-libgcc -I <VISE>/sdk/include \
    -o lmaps_gps.asi lmaps_gps.c transit_feed.c nav_wide.c vehicle_feed.c
```

The plugin draws lines through the game's GPS and reads vehicle positions from memory. It writes to game memory in one
place only: a flag that allows longer walking paths. It checks the game's code before it reads or writes, and the
features that depend on it turn themselves off on other game versions.

## Controls

| | Controller | Keyboard |
|---|---|---|
| Move the selection | D-pad up / down | Up / Down |
| Change page | LB / RB or D-pad left / right | Left / Right |
| Select | A | Enter |
| Close the app | B | Backspace |

## Troubleshooting

`vise.log`, in the folder of your VISE runner, shows what went wrong. Lines from the app start with `[LMAPS]`, lines from
the plugin with `[LGPS]`.

- **The app is not on the phone.** Check that every `lmaps_*.luau` file is in `scripts/lib/` and that `icon.png` and
  `splash.png` are in `scripts/leonida_maps/`.
- **Icons are missing in the app.** Check that `shapes.png` is in `scripts/leonida_maps/`.
- **The app is in English, but the game is not.** Chinese, Japanese, Korean and accented letters take a moment to prepare
  after the game starts. If the text stays English after you have changed the game language, restart the game.
- **No lines and no live times.** The plugin is not running. Check that `lmaps_gps.asi` is in `plugins/` and restart the
  game. The log should say `[LGPS] ready`.
- **The log says `game code differs`.** The plugin does not support your version of the game.
- **There is a route but no red line.** The line is drawn once you select Walk or a transit trip on the Picks page.
- **The game's blue line to Tequesta station disappears.** The game often finds no road route there. This is not caused by
  the app.

To report a problem, open an issue with your game and VISE versions, where you were, what you expected, and `vise.log`.

## Known issues

- Traffic and red lights can make a bus or coach ride a minute or two of real time longer than estimated. At night, that
  can be more than half an hour on the game clock.
- At Crosstown, the last stop of the Mule City Line, the app may tell you to get off too early. Wait until the train stops.
- If a different line reaches your stop first, the app does not warn you until you are on it. Check the line before you
  get on.
- A few bus stops in the data may not exist in the game.
- Around water or large empty areas, walking routes can be much longer than necessary.
- Driving and cycling estimates can be off, mostly on long drives that start in the city and on short rides to a station.

### Limits

- Transit plans have at most one transfer.
- Coach rides have no green line. The line the game shows on a coach is a driving route, not the way the coach goes.
- A rental spot farther away may turn out to be empty. The app then guides you on foot.
- VISE has room for a limited number of Chinese, Japanese and Korean characters, shared with other mods. After switching
  between these languages, the app may stay in English until you restart the game.
- Japanese and Traditional Chinese have not been checked in the game yet.
- Chinese, Japanese, Korean and some accented letters are drawn in a different font, without bold.

## Project layout

- `scripts/leonida_maps.luau`: main script, schedules the modules
- `scripts/lib/`: modules (`lmaps_walk*`, `lmaps_transit*`, `lmaps_drive*`, `lmaps_ui`, ...), translations
  (`lmaps_lang*`) and generated data
- `plugin/`: source of `lmaps_gps.asi`

## How it was made

I have only just started learning to make mods, and this is my first one. Most of the code was written by
[Claude Code](https://claude.com/claude-code), Anthropic's AI coding tool. I came up with the idea, decided how the app
should work, and tested it in the game.

## License

[MIT](LICENSE). Exceptions and credits are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

This is an unofficial fan project. It is not affiliated with Rockstar Games, Take-Two Interactive or Google.
