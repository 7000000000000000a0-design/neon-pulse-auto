# neon-pulse-auto

Matcha (external) script that clicks every circle in the arcade's **Neon Pulse** rhythm game.

## Usage

Run in Matcha, then open Neon Pulse:

```lua
loadstring(httpget("https://raw.githubusercontent.com/7000000000000000a0-design/neon-pulse-auto/main/neon_pulse_auto.lua"))()
```

Running it again replaces the running copy. To stop it: `getgenv().NeonPulseRunId = "stop"`.

## How it works

- Finds the game by its song label (the text containing "BPM") and searches that ScreenGui.
- Each note is a numbered circle. Its ring is the object centred on the circle that keeps getting closer to it.
- Each note is clicked once, either when the ring is almost on the circle or right after the ring disappears. The cursor is moved to the circle's centre first.
- The cursor position is read back after each click, and the GUI-to-screen offset corrects itself.

Tuning is at the top of the script: `FIRE_RATIO` and `FIRE_MIN_GAP` set how early to click, and `MOVE_SETTLE` sets the delay between moving and clicking.

The log goes to `<matcha workspace>/neon_pulse_log.txt`. When the game first opens, it includes a one-time map of the game's GUI.
