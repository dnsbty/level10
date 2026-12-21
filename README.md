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

During a rolling deploy, Horde restarts games on another node. Before a game
exits, `Level10.StateHandoff` publishes its state and waits up to three seconds
for connected peers to confirm that they have the same state. Games wait in
parallel. If a peer fails to confirm, the game logs a warning and shutdown
continues. A restarted game without a saved copy starts in a new lobby.

Keep at least two nodes connected during a deploy. The outgoing node runs
the handoff code. For the first rollout from the old 200-entry sync limit,
choose a time with no active play. Upgrading the receiving node alone cannot
protect games on an old sender.

Run `mix test test/level10/state_handoff_test.exs` to exercise a shutdown with
600 games and a delayed receiver. The test compares each game's complete state
before and after the transfer. To stop a node manually in a local cluster,
run this command in its IEx session.

```
:init.stop()
```

## Production

You can build a docker image that can run anywhere docker images can with `docker build .`

The official version of Level 10 runs in [Digital Ocean
Kubernetes](https://m.do.co/c/757db256ded5). You can do the same by tweaking a
few files in [the deployment manifest](k8s/deployment.yaml) and running `kubectl apply -f k8s`

## Contributing

Information about contributing can be found in [CONTRIBUTING.md](CONTRIBUTING.md)
