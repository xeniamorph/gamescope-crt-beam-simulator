# gamescope CRT Beam Simulator

Repo contains two small patches to gamescope to facilitate the function of refresh cycle shaders like the CRT beam shader from Blur Busters' Mark Rejhon.

- First, the CRT beam shader needs to be redrawn every display refresh, regardless of the game's underlying framerate. gamescope actually had the `gamescope_always_paint` flag already from a previous commit, but was made a no-op after a refactor, so `0002-reshade-Restore-gamescope_always_paint-handling.patch` just restores the logic that consumes `gamescope_always_paint` and forces a refresh every vblank.

- Second, the CRT beam shader also needs to blend the three most recent frames together to eliminate artifacts, but a block in the reshade handler for gamescope was discarding the reshade textures every frame, which actually deviates from ReShade's behavior of only clearing render targets when, well, `ClearRenderTargets` is true, and it defaults to false. The second patch gets rid of that block and puts a comment explaining the change.

I think the case for a pull request to gamescope is pretty clean (restoring functionality that was lost and improving reshade compliance/compatibility), but I'm a complete novice who could only do any of this with Claude Code and can't check these changes against the entire logic of `reshade_effect_manager.cpp` and `steamcompmgr.cpp` to see if it does in fact make sense to do it this way.

Anyway, I've also got a rewrite of the beam shader in reshade's .fx format, here, that parts pretty self-explanatory. You can apply the patch to a source copy of gamescope with:

```sh
git clone https://github.com/ValveSoftware/gamescope
cd gamescope
git checkout 2be5e1c        # or current main, if they still apply
git am /path/to/this/repo/patches/*.patch
```

and build with:

```sh
cd /path/to/gamescope/
ninja -C /build
```

And the shader should live in `~/.local/share/gamescope/reshade/Shaders`, e.g.,:

```sh
cp shaders/CRT.fx ~/.local/share/gamescope/reshade/Shaders/
```


Unfortunately, it works much better in a native gamescope session than nested in wayland, which can cause horizontal seams between the fake crt beam sections, so I've been switching to a tty with Ctrl+Alt+F3 (or F4 or F5, etc.) and running it for testing with:

```sh
/path/to/gamescope/repo/build/src/gamescope -W <your display width> -H <your display height> -O <your display adapter name> -r <your refresh rate> --reshade-effect CRT.fx -- <whatever app>
```

Oh yeah, you should also customize the shader for your particular display and use case, since the defaults assume you have a 240 Hz LCD and want to simulate 60 Hz output with a top-to-bottom scan, though it should auto-detect your refresh rate and the setting is just a fallback. OLED vs LCD isn't automatically checked, though, so if you have an OLED you want to select it by customizing `DisplayType` or setting `RuntimeLCDAntiRetention` to false.

You should also set your display to fixed refresh mode if you have variable refresh rate, since refresh timing is very strict here. I've heard that variable refresh rate is theoretically possible for this algorithm, but this version doesn't support it.

What else, uhh, here's a split screen option for demoing it so you can see the difference, and you can adjust the trade-off between brightness and motion clarity with `RuntimeGainVsBlur`. You can also choose between top-to-bottom refresh (default), bottom-to-top refresh, left-to-right refresh, right-to-left refresh, or global refresh with `ScanDirection`. Left and right are probably only useful if you use your display in portrait mode. Oh yeah, there's also a slow motion mode controlled by `RuntimeFpsDivisor` so you can see how it works or debug issues.

I think that's pretty much everything, thanks to Mark Rejhon from Blur Busters and Timothy Lottes for the original algorithm, Rikiar73574 for the idea, isOwen for writing the original `.fx` file I used for testing before realizing that it was unlicensed and I needed to rewrite the shader from scratch, and Claude from Anthropic for doing all the work.
