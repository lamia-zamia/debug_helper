# Pixel scenes

[Back to README](../README.md)

Requires NoitaDearImGui and Component Explorer for the View menu.

Open `View` > `Debug Helper` > `Pixel scenes`.

Draws a box around every pixel scene overlapping the screen, whichever mod or part of the game added it. The boxes are not drawn while the game is paused.

Hover a box to see the scene's file, position, size and state:

- `queued`: the game has the scene but has not processed it, usually because its chunks are not loaded.
- `old`: the game has processed the scene and will not try again. This does not prove it was placed successfully.
