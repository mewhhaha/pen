# Working on this game

`README.md` lists the files and commands. Work in a loop with the running game
instead of guessing what an edit does.

1. Someone has usually started `pen dev` already. If `pen live` says that no game is
   running, start `pen dev --headless` in the background.
2. Edit the source. Then run `pen live built shot=now`. It waits until the edit has
   compiled and the running game has loaded it with its state kept. If it fails, the
   answer has the compiler's message with its file and line. Fix that first.
3. Look at the picture that the answer names.

`pen live` plays its steps in order and answers with one line of JSON:

- Time: `pause`, `resume`, `step=N`, `rewind=N`, `wait=N` (frames).
- Look: `shot=NAME`, `region=X,Y,W,H,NAME`, `point=X,Y,NAME`. For motion use
  `film=NAME,4 wait=60 cut`, which puts the pictures side by side in one image.
- Play: `key=Space`, `down=K`, `up=K`, `click=X,Y`, `move=X,Y`.
- Command: `game=EVENT,V` for an event declared in `pen.json`, `tune=NAME=VALUE`,
  `ask=log`, `ask=frame`.
- `mark` waits until the player points at something (Ctrl+Shift+M). Use it when they
  say "this here".

Coordinates use a page 960 wide. Multiply a position in a picture by 960 and divide
by the picture's width.

To try a situation often, declare an event for it under `protocol` in `pen.json`, run
`pen codegen`, handle it in `src/game.sq` and send it with `game=`.

Pictures go to `.pen/shots`. Run `pen test-squid` before you finish. Do not edit `pen/`,
which is generated.
