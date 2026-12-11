# Thread

Thread is a dependency-aware service framework and networking layer for Roblox. It provides structured services, typed client contracts, predictable startup and shutdown, middleware, validation, rate limiting, Promises, and small utility modules without runtime dependencies.

[Documentation](https://realthonik.github.io/Thread/) · [Installation](https://realthonik.github.io/Thread/installation.html) · [API reference](https://realthonik.github.io/Thread/reference.html) · [Releases](https://github.com/realthonik/Thread/releases) · [Changelog](CHANGELOG.md)

## Why Thread

- Services initialize and start in dependency order.
- Client methods, Signals, and Properties are declared beside server behavior.
- Remote payloads can be validated (including validators generated from your config), limited, and transformed through middleware.
- Client methods can be called with or without yielding (`GetMoney()` or `GetMoneyAsync()`), and frequent updates can be batched per frame.
- Service readiness is published only after a successful lifecycle.
- Startup, shutdown, retries, timeouts, and cancellation use a built-in Promise implementation; lifecycle hooks can have their own timeouts.
- A metrics hook reports the outcome, timing and payload size of every service remote call.
- The runtime is pure Luau and has no third-party dependencies.

## Install

### Roblox Studio asset

1. Open the [`v1.3.0` release](https://github.com/realthonik/Thread/releases/tag/v1.3.0).
2. Download `Thread.v1.3.0.rbxm`.
3. Drag it into Roblox Studio.
4. Move the `Thread` ModuleScript to `ReplicatedStorage.Packages`.

```lua
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Thread = require(ReplicatedStorage.Packages.Thread)
```

### Rojo

Map `src` as the `Thread` ModuleScript:

```json
{
  "ReplicatedStorage": {
    "Packages": {
      "$className": "Folder",
      "Thread": {
        "$path": "src"
      }
    }
  }
}
```

### Wally

The repository includes a Wally manifest for `realthonik/thread@1.3.0`. Check the [Wally package page](https://wally.run/package/realthonik/thread) before installing because corrected versions must be published separately and Wally versions are immutable. Use the Studio asset when `1.3.0` is not listed.

```toml
[dependencies]
Thread = "realthonik/thread@1.3.0"
```

## Quick start

Define a server service:

```lua
-- ServerScriptService/Services/MoneyService.luau
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Thread = require(ReplicatedStorage.Packages.Thread)

local balances = {}

local MoneyService = Thread.CreateService({
    Name = "MoneyService",
    Client = {
        GetMoney = function(self, player)
            return self.Server:GetMoney(player)
        end,
        MoneyChanged = Thread.CreateSignal(),
    },
})

function MoneyService:GetMoney(player)
    return balances[player] or 0
end

function MoneyService:GiveMoney(player, amount)
    balances[player] = self:GetMoney(player) + amount
    self.Client.MoneyChanged:Fire(player, balances[player])
end

return MoneyService
```

Register and start services on the server:

```lua
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")
local Thread = require(ReplicatedStorage.Packages.Thread)

Thread.Register(ServerScriptService.Services)
Thread.Start():catch(warn)
```

Build the matching client proxy:

```lua
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Thread = require(ReplicatedStorage.Packages.Thread)

local MoneyService = Thread.Channel.BuildClient("MoneyService")

print(MoneyService:GetMoney())
MoneyService:GetMoneyAsync():andThen(print) -- same call, without yielding
MoneyService.MoneyChanged:Connect(function(balance)
    print("New balance:", balance)
end)
```

## Lifecycle

Thread performs startup in this order:

1. Register service modules.
2. Validate and topologically sort dependencies.
3. Bind and validate server remotes.
4. Await `ThreadInit` for each healthy service.
5. Await `ThreadStart` for each healthy service.
6. Publish service readiness and resolve `Thread.Start()` and `Thread.OnStart()`.

`Thread.Stop()` awaits `ThreadStop` in reverse dependency order, and only for services whose `ThreadInit` succeeded. Failed services and their dependents are skipped and keep the `"Failed"` status. A failed critical service rejects startup.

See the [graphical execution model](https://realthonik.github.io/Thread/services.html#the-lifecycle) for the complete flow.

Set `InitTimeout`, `StartTimeout` or `StopTimeout` (seconds) on a service to fail a hook that takes too long. A Promise returned by the hook is cancelled when it times out; a hook that yields directly keeps running in the background.

```lua
Thread.CreateService({ Name = "DataService", InitTimeout = 10, ThreadInit = loadProfiles })
```

Wait for one service instead of all of them:

```lua
Thread.GetServiceAsync("DataService"):andThen(function(DataService) ... end)
Thread.ServiceStarted:Connect(function(name, service) print(name, "started") end)
```

In Studio, `Thread.ReloadService(newDefinition)` stops a running service, rebuilds its remotes and starts the new definition with the same `Name`. Clients must call `BuildClient` again afterwards.

## Networking features

**Async client methods.** Every client method `Foo` also has `FooAsync`, which returns a Promise instead of yielding:

```lua
MoneyService:GetMoneyAsync():andThen(print):catch(warn)
```

**Batched signals.** `Thread.CreateBatchedSignal()` queues server-to-client fires and sends them once per frame as one remote call per player, in order. Use it for many small, frequent updates.

**Server-side Property helpers.** `Property:Observe(fn)` works on the server, where `fn(value, player)` gets `player == nil` for `:Set` and the affected player for per-player changes. `Property:SetFilter(predicate, value)` sets an override for every current player who matches, for example one team.

**Middleware arguments.** Inbound and outbound middleware may change, insert or remove arguments in `args`. `args.n` follows those changes unless the middleware sets it itself.

**Rate limits.** `RateLimit` and `InvokeRateLimit` are calls per second per player and remote. `0` blocks the remote completely; use `math.huge` for no limit. Property reads use the service's `InvokeRateLimit`.

**Metrics.** `Thread.Channel.SetMetricsHook(fn)` receives one event per server-side Method call and inbound Signal: `Service`, `Remote`, `Kind`, `Player`, `Outcome` (`"Ok"` or an error code such as `"RATE_LIMITED"`), `Duration` and `PayloadBytes`.

**Validation from `thread.config.json`.** `scripts/generate.py` writes `src/Generated/Policies.luau` with validators for the argument types listed in the config (`number`, `string`, `boolean`, `Instance`, `Player`, table types and optional `T?`; other types accept anything). Enable them with `Thread.Configure({ GeneratedValidation = true })` before `Thread.Start()`. A service's own `RemotePolicies` entry wins over the generated one.

A low-level `Channel.On` or `Channel.SetFunction` name can't match a service name that uses the same remote class; Thread reports the clash instead of failing later.

## Project layout

```text
src/                     Runtime package
Tests/                   Unit, Lune and Studio integration tests
docs/                    Documentation website
generated/               Standalone generated contracts for tooling
scripts/generate.py      Metadata and type generator
thread.config.json       Package and generation source of truth
default.project.json     Release asset build
dev.project.json         Unit-test place build
integration.project.json Studio integration place build
```

Generated files under `src/Generated/` are part of the runtime. Do not edit generated files directly. Change `thread.config.json`, then regenerate them.

## Development

Install the pinned tools:

```powershell
rokit install
```

Regenerate and verify package metadata:

```powershell
python scripts/generate.py
python scripts/generate.py --check
python scripts/test_generate.py
```

Run the Studio-free tests for Promise and the utility modules:

```powershell
lune run Tests/Lune/run
```

Run static checks and build the release asset:

```powershell
stylua --check src Tests generated
selene src Tests generated
wally manifest-to-json
rojo build default.project.json --output build/Thread.rbxm
rojo build dev.project.json --output build/ThreadTests.rbxlx
rojo build integration.project.json --output build/ThreadIntegration.rbxlx
```

The optional Studio integration job uses:

```powershell
./scripts/run_studio_tests.ps1
```

## Documentation

The website contains the detailed guides that previously lived in this README:

- [Services and lifecycle](https://realthonik.github.io/Thread/services.html)
- [Client tables and networking](https://realthonik.github.io/Thread/client-table.html)
- [Dependencies, middleware, and failure](https://realthonik.github.io/Thread/dependencies-middleware.html)
- [Configuration and low-level Channel API](https://realthonik.github.io/Thread/configuration.html)
- [Promise](https://realthonik.github.io/Thread/promise.html)
- [Utility modules](https://realthonik.github.io/Thread/utilities.html)
- [Cheat sheet and API tables](https://realthonik.github.io/Thread/reference.html)

## License

Thread is licensed under the [Mozilla Public License 2.0](LICENSE).
