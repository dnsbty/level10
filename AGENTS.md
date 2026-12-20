# Working on Level10

Level10 is a real-time multiplayer card game built with Elixir and Phoenix.
Both LiveView and Phoenix Channels expose the same in-memory games.

## Local development

- Use the Elixir and Erlang versions in `.tool-versions`. Run `mix deps.get`
  from the repository root. There is no database to set up.
- Start the app with `mix phx.server` at http://localhost:4000. Set `PORT`
  to use another port. Phoenix starts esbuild and Tailwind watchers.
  Skip the Yarn step in the README and the npm step in `mix setup` while
  `assets/` has no package manifest.
- To play as two people, use separate browser sessions (for example, a
  regular window and a private window). Tabs share a session and player ID.

## Where changes belong

- Use `Level10.Games` (`lib/level10/games.ex`) for game commands and queries
  from the web layer. Keep process lookup and GenServer calls behind this API.
- Put game rules and state transitions in `lib/level10/games/game.ex`.
  See `levels.ex` for level requirements and `card.ex` for card operations.
  Enforce move legality on the server even when the UI disables a move.
- Each `GameServer` owns one game's state. Keep callbacks focused on invoking
  game logic, storing the result, replying, and triggering side effects.
  A rejected move should leave state unchanged and emit no success events.
- Horde supervises games and registers them by join code. When changing game
  state or process lifecycle, check `StateHandoff` for rolling deploys and
  `Reaper` for inactive games. The README describes local cluster testing.

## Multiplayer changes

- Trace a changed PubSub event from `game_server.ex` to its consumers in
  `lib/level10_web/live/` and `lib/level10_web/channels/game_channel.ex`.
  Preserve channel event names, payloads, and error replies unless the task
  calls for a protocol change.
- Check initial state and reconnects alongside live updates. For example,
  compare `GameChannel.current_state/2` with the corresponding `handle_info/2`
  handlers. A player who refreshes should see the same game as one who stayed.
- Keep hands private. Broadcast hand counts to the game and send each player
  only their own cards. Never send the full game struct to clients.

## Tests and checks

- Follow `CONTRIBUTING.md` for documentation and typespecs. Add tests for
  behavior changes, including rejected moves when relevant.
- For rule changes, build explicit game states as in
  `test/level10/games/game_test.exs` and run `mix test test/level10/games/game_test.exs`.
  See `test/level10/games_test.exs` for isolated Horde process tests.
- Run `MIX_ENV=test sh bin/run-checks.sh` before handing off code changes.
  This runs the CI checks for formatting, strict Credo, and ExUnit.
  Mix treats compilation and test warnings as errors.
