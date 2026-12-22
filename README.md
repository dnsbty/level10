<h1 align="center">
  Level10
</h1>

<h4 align="center">
  A real-time multiplayer card game written with
  <a href="https://github.com/phoenixframework/phoenix_live_view">Phoenix LiveView</a>
  <br><br>
  <img src="https://user-images.githubusercontent.com/3421625/90838024-eccc1100-e310-11ea-8685-59ae938b9bae.gif" alt="Animated gif of Level 10 in action">
</h4>

## Development

After cloning the repo:

- Install dependencies with `mix deps.get`
- Install Node.js dependencies with `(cd assets && yarn)`
- Start Phoenix endpoint with `mix phx.server`

Now you can visit [`localhost:4000`](http://localhost:4000) from your browser.

### Simulate clustering

Level 10 takes advantage of Erlang clustering for scale and uptime purposes.
While in development mode, the application uses Libcluster's Gossip strategy if
a node name is provided when starting the application.

Thus, clustering can be simulated by starting up the application as follows:

```sh
# In one terminal window
PORT=4000 iex --cookie level10 --name 4000 -S mix phx.server

# In a different terminal window
PORT=4001 iex --cookie level10 --name 4001 -S mix phx.server
```

#### State Handoff

Fly uses blue-green deployments. It starts replacement machines alongside the
old ones and waits for each replacement's `GET /health` to return 200 before
switching traffic and stopping the old machines.

At startup, `Level10.ClusterReadiness` returns 503 until the connected nodes
match the running machines listed by Fly's private DNS, including this machine.
Both Horde services must see every node, game counts must agree, and every
node must have a handoff process. The checks must pass twice, five seconds
apart, with the same machines. Empty DNS results block startup. A machine
listed alone can start on its own. After startup, losing a peer does not
take the remaining machine out of service.

When an old machine shuts down, Horde restarts its games on the remaining
nodes. Before a game exits, `Level10.StateHandoff` publishes its state and
waits up to three seconds for connected peers to confirm receipt. Games
wait in parallel. If a peer fails to confirm, the game logs a warning and
shutdown continues. A sudden crash can still lose games held in memory.

Horde reuses the original lobby creation arguments on restart. Each receiver
remembers remote game registrations for one minute after removal and keeps
a local copy of each incoming snapshot for five seconds. If the shared save
has already been claimed, a restart can use that local copy. If neither copy
is available for a known remote game, the game process waits up to three
seconds for the snapshot and then stops without creating an empty lobby.

If Horde misses a restart, `Level10.HandoffRecovery` checks for snapshots
saved in the 30 seconds before a node left. After a two-second delay, one
surviving node retries up to 30 times at two-second intervals. Recovery waits
for cluster membership and registrations to agree. It skips games that are
already running and requires the same snapshot on every survivor. If the
snapshot has disappeared, recovery stops without creating a fresh lobby.

Run `mix test test/level10/state_handoff_test.exs` to exercise a shutdown with
600 games and a delayed receiver. The test compares each game's complete state
before and after the transfer. To stop a node manually in a local cluster,
run this command in its IEx session.

```
:init.stop()
```

## Production

You can build a docker image that can run anywhere docker images can with `docker build .`

Production runs on Fly.io. The [CI workflow](.github/workflows/ci.yml) deploys
changes to `main` after tests pass using [fly.toml](fly.toml).

## Contributing

Information about contributing can be found in [CONTRIBUTING.md](CONTRIBUTING.md)
