# Working with an agent

`pen dev` reloads a game as its source changes and keeps its state. `pen live`
lets an agent, or any other program, take part in that session: stop time, play,
look at the picture, and wait until its last edit runs. There is
nothing to set up, and `pen new` writes an `AGENTS.md` that explains the loop to
an agent. These commands are in the Goose CLI, `pen-goose/out/pen`.

```sh
pen dev                                   # or pen dev --headless without a window
pen live pause shot=now                   # in the same checkout, from anywhere
```

Each call plays the [script steps](determinism.md) given to it, in order, and
prints one line of JSON:

```json
{"ok":true,"frame":136,"paused":true,"size":[1920,1280],
 "captures":[{"kind":"shot","path":"/home/you/marble/.pen/shots/now.png","frame":136}],
 "log":["game reloaded at frame 120, state preserved"]}
```

`log` holds what the session reported since the previous answer. The exit status
is 1 and `error` says why when a step could not be done.

## Edit, wait, look

`built` waits until the edits made before it have compiled and the game runs
them. If they do not compile, the answer has the compiler's message with its file
and line, and the last good build keeps running.

```sh
pen live built shot=after
```

```json
{"ok":false,"error":"the last edit was not accepted, the game keeps running without it",
 "build":{"ok":false,"message":"src/game.sq:245:1: [SYNTAX_ERROR] …"}}
```

A refused shader, catalog or changed state schema is reported the same way.
Asset recipes from `pipeline.json` run beside the compiler. `built` covers their
outputs once they are written, and does not wait for a recipe to start.

## See

| Step | Saves to `.pen/shots` |
| --- | --- |
| `shot=NAME` | The whole picture |
| `region=X,Y,W,H[,NAME]` | An area of it |
| `point=X,Y[,NAME]` | The surroundings of a point, with the point outlined |
| `film=NAME[,EVERY]` … `cut` | Every sixth frame, or every `EVERY`th, as numbered pictures, and `NAME.png` with up to 24 of them side by side |

Coordinates use a page 960 wide, whatever the window's size. Multiply a
position in a picture by 960 and divide by the picture's width. A region or a
point also lists the interface elements below it.

A film shows motion in one image, so an agent that cannot watch a video can still
judge an animation:

```sh
pen live film=jump,4 key=Space wait=60 cut
```

## Play and command

- `pause`, `resume`, `step=N` and `rewind=N` move through time. Input sent while
  the game is paused arrives with its next frame.
- `key=K`, `down=K`, `up=K`, `click=X,Y`, `move=X,Y`, `type=TEXT` and `wait=FRAMES`
  play it like a person.
- `game=EVENT[,V...]` sends an event that `pen.json` [declares](extensions.md), and
  `tune=NAME=VALUE` changes a tunable. These are the way to give a running game
  instructions of its own: declare an event such as `Spawn`, and an agent can use it
  at once.
- `overlay=/COMMAND` and `console=CODE` run a developer or game console command.
- `ask=OPERATION[,NUMBER...][,TEXT]` asks the developer service, such as `ask=frame`,
  `ask=log` or `ask=memory`.

## Let the player point

`pen live mark` waits until the player marks something in the running game and
answers with a picture of it and its position.

**Ctrl+Shift+M** marks the pointer's position in every windowed `pen dev`. A game
with developer tools can add Ink's `ink/pen/review`: **F7** turns it on, **F4**
marks a point, or an area when the pointer moves while it is held, and **F8**
starts and stops a film. Marks made before the agent asks wait for its next call.

## Edit the scene as text

A game with [scenes](state-adapters.md) saves them as numbers. Next to
`src/main.scene`, pen can keep `src/main.scene.json`, a readable copy with one
row for each thing in the scene:

```json
{
  "spawn": [0, 0, 0],
  "floors": [
    {"at": [-5.2, 0, -15.6], "material": 5},
    {"at": [-5.2, 0, -10.4], "material": 5}
  ]
}
```

While `pen dev` runs, the two follow each other. Saving the text loads it into the
running game, as an edit that the game's own undo takes back. Saving in the game's
editor writes the text. A mistake in the text is reported with its line or row, and
the game keeps its scene. At startup the text wins.

`pen scene` writes the first text from `src/main.scene`, or updates `src/main.scene`
from the text without running the game. `pen scene --check` only compares them, for
CI. `pen live scene` saves the scene as it is in the running game.

A scene in Ink's own format needs no description, though its rows are only
numbered values. For names, describe the lanes the game writes, in order, in
`src/assets/scene.json`:

| Item | Meaning |
| --- | --- |
| `"yaw"` | One number |
| `{"name":"at","lanes":3}` | A short vector |
| `{"name":"kind","values":["lamp","fire"]}` | A number written as a word |
| `{"constant":17742}` | A lane that is always the same |
| `{"count":"floors"}` | How many rows, numbers or characters follow under that name |
| `{"rows":"floors","fields":[…]}` | That many records |
| `{"list":"weights"}`, `{"text":"message"}` | That many numbers, or characters |

An item with `"when": {"name":"version","min":3}` exists only if that earlier number
is large enough (`"equals"` also works). Two `rows` items with the same name describe
two groups of lanes of the same records. Pen checks each text it writes by reading it
back, and does not write one that would load differently.

## How it works

A request is a file in `.pen/live` of the checkout, which the session reads between
two frames. There is no port to open, and only a program that can already write the
checkout can send one. A session runs one request at a time. One that waits for the
player gives way to the next. Runs without `pen dev`, packages and net sessions never
read it.
