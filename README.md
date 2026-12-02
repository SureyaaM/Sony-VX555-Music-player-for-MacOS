# 🎵 Aurora

**A music player for macOS that looks and feels like the Sony VX555.**
The part you'll remember is the light — a glowing row of spectrum bars that jumps on the bass and drifts back down with weight.

This folder is named after the visualizer, because the visualizer is the reason the app exists. The app itself is called Aurora.

## 🎬 See it in action

![Aurora — the spectrum bars and record player](assets/2026-12-02_18-58-29.png)

![Aurora — spinning record, spectrum bars and transport in motion](assets/demo.gif)

*The screenshot above is the app as it looks today — Sony-inspired spectrum bars, wood deck, record player and transport. The gif above is the same run in motion.*

## The thing that made me build this

In the 2000s, Sony made a little music system, the VX555, with a glowing row of spectrum bars on the front. They jumped up on the bass and drifted back down with a little weight, like the sound had a body to it. People remember displays like that the way they remember a specific house.

I was one of those people. I kept thinking about it for a long time, so I built a music player, and I built the display first.

Aurora's visualizer is that same feel, rebuilt: twenty-five bands of frequency that rise with the music, hold their height for a beat, and then fall. It's drawn in a glowing tube style, because that is what made the original feel alive. You can tune how long the peaks hang and how fast they drop, or save a look and leave it alone.

That is the star of the show. Everything else is a good music player, which it also happens to be.

## What it does, the boring-but-nice part

It plays the MP3s you already own. Point it at your Music folder or a few loose files and it builds a library. It does the ordinary things well:

| 🎵 | Play, pause, next, previous & a drag-to-scrub bar | The ordinary stuff works well.|
| 🔀 | Shuffle & repeat (off / all / one) | Never retrace your steps.|
| 🎚️ | Crossfade between songs | No dead air; the next track fades in before the current one lets go.|
| 📋 | Playlists, made and edited in the sidebar | Drag songs in or right-click → Add to Playlist.|
| 💡 | Keeps the screen awake while playing | The Mac sleeps normally when you stop.|
| 🎨 | Six color presets + custom hex + saved **color packs** | Flip between looks without touching the defaults.|

It has no account, no subscription, no cloud, and no little voice narrating what it does next. It is just your files, playing.

## What you need

- macOS 13, Ventura, or newer.
- An Apple Silicon Mac, so an M1, M2, M3, or M4. This is a native ARM build.
- Some music files.

## Getting Aurora

The easy way is the **Releases** page of this repo. Download the zip, unzip it, and drop `Aurora.app` into your Applications folder.

The first launch has one catch, and it is worth doing it the right way. Aurora is built on a Mac and signed for local use, so macOS does not know who to trust yet. Do not just double-click it. Right-click, or Control-click, `Aurora.app` and choose **Open**, then click **Open** in the dialog that pops up. That is the whole dance. After that it opens normally, forever.

It is safe to open: the code is all right here, the app makes no network connections, and it never sends anything anywhere. Read through it first if that is your thing.

When Aurora asks to open your Music folder, say **Allow**. If your music lives somewhere else, or you would rather not grant folder access, hit **Import** and point it straight at your files or folders.

The tinkerer way is to build it yourself. You will need Xcode 15 or newer, and the command line tools are enough. Clone the repo, then from inside it:

```bash
./build.sh release        # or: ./build.sh debug
open build/Aurora.app
```

The script compiles the Swift sources, assembles a real `.app` bundle, and signs it for local use. The finished app lands in `build/`.

## Using it

Add your music once and the library remembers it. The **+** in the sidebar makes a playlist; drag songs in, or right-click a song and choose *Add to Playlist*.

The visualizer has three knobs in Settings, and honestly they are the fun part to play with:

| Knob | Default | What it does |
|---|---|---|
| Peak Hang Time | 250 ms | how long a peak holds before it starts to fall |
| Fall Acceleration | 0.55 | how quickly the falling peaks drop |
| Blend Length | 1.2 s | how long the crossfade between two songs lasts |

You can pick the theme and peak colors from six presets or a custom hex value, and save a whole combination as a **color pack** so you can flip between looks. Everything stays on your Mac.

**Space** is play/pause anywhere in the app. The mouse does the rest.

## Where your stuff lives

Your library (titles, artists, durations) is saved in `~/Library/Application Support/com.aurora.player/library.json`. Playlists and settings live in the ordinary per-app storage macOS gives each program. There is no analytics, no sync, and no network access, full stop.

## When it acts up

- **"macOS can't open Aurora."** That is the first-launch trust prompt, not a real problem. Right-click, **Open**, then **Open** again (see above). Do it once and it is remembered.
- **"My music folder will not open."** If macOS blocks the Music folder for privacy, use **Import** and point straight at your files.
- **"No sound."** Check your Mac's volume and that the right output device is selected. Aurora plays through whatever the system uses.

## For the curious

It is one Swift package: SwiftUI for the interface, AVFoundation for the audio, and a small hand-rolled FFT feeding the spectrum. If you want to see how the light actually works, the two crossfade channels live in `PlaybackEngine.swift` and the peak physics live in `Spectrum.swift`. Build it with `./build.sh` and poke around.

If you find a bug, open an issue. If a feature is missing that you would actually use, open one for that too.

## Roadmap

A few things I still want to do: split the audio and spectrum engines so I can write real unit tests for them, fold the playlists into the library file, and swap a couple of older macOS APIs for their newer versions. Nothing urgent, just the next pile of good problems.

## 📖 README guide — view & edit it like GitHub does

The raw file on disk looks plain, but GitHub renders it beautifully. To see the rendered version:

- **In your browser** — open https://github.com/SureyaaM/Sony-VX555-Music-player-for-MacOS (or run `gh browse` from the repo). The README renders right on the repo page, with images and tables formatted exactly as GitHub shows them.
- **To edit it directly** — click the pencil icon (✏️) next to `README.md` on that page, or go straight to https://github.com/SureyaaM/Sony-VX555-Music-player-for-MacOS/edit/main/README.md — you get a live editor with a preview pane on the right, so you can see colorful changes as you type.
- **To preview locally** — install `grip` (`brew install grip`) and run `grip README.md`, or open the file in VS Code with Markdown Preview (Cmd+Shift+V).
- **To add your video/gif** — drop the file into `assets/` (e.g. `assets/demo.gif`), then reference it in the README with `![alt text](assets/demo.gif)` — GitHub renders it inline, just like the screenshot above. The gif in this repo is already embedded.

## License

Aurora is MIT licensed. Use it, break it, rebuild it.

I built it for the love of it, mostly for the light. Say hi if the bars do not behave.
