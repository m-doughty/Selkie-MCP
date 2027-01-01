[![Actions Status](https://github.com/m-doughty/Selkie-MCP/actions/workflows/test.yml/badge.svg)](https://github.com/m-doughty/Selkie-MCP/actions)

NAME
====

Selkie::MCP - Expose a running Selkie application's live state to MCP clients over loopback HTTP

SYNOPSIS
========

```raku
use Selkie::MCP::Bridge;
use Selkie::MCP::Lifecycle;
use Selkie::MCP::Registrar;
use Selkie::MCP::Toolkit;

#| Everything this application is willing to tell an agent about the
#| document it currently has open. Every query runs on the loop thread,
#| so it may read anything the UI can read.
class My::App::Toolkit does Selkie::MCP::Toolkit {
    has $.workspace is required;

    method default-prefix(--> Str) { 'budget' }

    method register(Selkie::MCP::Registrar:D $registrar) {
        $registrar.tool: 'summary',
            description => 'Money left to assign, and how much is overspent.',
            params      => {
                period => {
                    type        => 'string',
                    description => 'Budget period as YYYY-MM-DD; defaults to the open one',
                },
            },
            query       => -> %args {
                my $view = $!workspace.view(%args<period>);
                {
                    period          => $view.period,
                    ready_to_assign => $view.ready-to-assign,   # integer pence
                    overspent_count => $view.overspent.elems,
                };
            };

        $registrar.tool: 'periods',
            description => 'Every budget period this file knows about.',
            query       => -> %args { { periods => $!workspace.periods } };
    }
}

# --- while the app is being built, on the loop thread ---
my $bridge = Selkie::MCP::Bridge.new;
$bridge.register($store);
$bridge.plug(My::App::Toolkit.new(:$workspace));

# --- when the user switches the server on, or moves it, or off ---
my $mcp = Selkie::MCP::Lifecycle.new(
    :$bridge,
    name         => 'myapp:household',
    version      => '1.0.0',
    token-path   => $*HOME.add('.myapp/mcp-token'),
    instructions => { 'Read-only. Integer pence. Call budget_periods first.' },
);

# Returns at once. A bind, a Cro server and a self-probe are up to a
# couple of seconds, and they happen on a worker.
$mcp.apply($store, enabled => True, port => 7440);
# ...a moment later, from that worker: $store.dispatch('mcp/started',
#    url => 'http://127.0.0.1:7440/mcp', port => 7440)

$mcp.status;                   # { running => True, port => 7440,
                               #   url => 'http://127.0.0.1:7440/mcp' }

# Moving it is the same call: the old server is stopped before this
# returns, so the port is free for the new one.
$mcp.apply($store, enabled => True, port => 7441);

# --- and on every exit path ---
LEAVE { $mcp.shutdown }
```

DESCRIPTION
===========

A [Selkie](https://github.com/m-doughty/Selkie) application knows things no file on disk does: which document is open, what the filter is set to, what the last recompute produced. `Selkie::MCP` puts a [Model Context Protocol](https://modelcontextprotocol.io) server in front of that, over loopback HTTP, so an agent can ask.

    claude mcp add --transport http myapp http://127.0.0.1:7440/mcp \
        --header "Authorization: Bearer $(cat ~/.myapp/mcp-token)"

The design problem it solves is a threading one. Every interesting answer lives on the Selkie loop thread; every MCP request arrives on a Cro thread; and `Selkie::Store.dispatch` is the only store method that may cross between them. So the work is split in two, and the split is why this distribution has the shape it does.

    Cro thread                          loop thread
    ──────────                          ───────────
    ask('budget_summary', %args)
      park { id, tool, args, query, vow }
      store.dispatch('selkie-mcp/call', :id, :tool)
      await vow, or the timeout ──────► tick: selkie-mcp/call handler
                                          → effect selkie-mcp/run { id }
                                        selkie-mcp/run: take(id), run query
                                          → vow.keep(data) / vow.break(x)
      ◄── encoded as an MCP tool result ──

INSTALLATION
============

```bash
zef install Selkie::MCP
```

Selkie::MCP depends on [Selkie](https://github.com/m-doughty/Selkie), [MCP::Server](https://github.com/m-doughty/MCP-Server), `Cro::HTTP` and `JSON::Fast`. Installing Selkie pulls [Notcurses::Native](https://github.com/m-doughty/Notcurses-Native), which ships prebuilt notcurses libraries for the common platforms — see its own README if you are on a platform that needs a source build.

THE MODULES
===========

  * [Selkie::MCP::Toolkit](Selkie::MCP::Toolkit) — the role **an application writes**. A bundle of tools, each a name, a description, a parameter spec and a query closure. Pulls in nothing but the registrar: no MCP, no Cro, no sockets, so a toolkit is unit-testable on its own.

  * [Selkie::MCP::Registrar](Selkie::MCP::Registrar) — what a toolkit registers into. Applies the prefix, validates names, parameters and annotations **at registration**, and hands back immutable snapshots.

  * [Selkie::MCP::Bridge](Selkie::MCP::Bridge) — the **store side**, and the rendezvous. Parks a call, dispatches an event, lets the loop thread run the query inside an effect. Has no idea HTTP exists, which is what makes it testable with a bare `Selkie::Store` and a `tick`.

  * [Selkie::MCP::Endpoint](Selkie::MCP::Endpoint) — the **network side**. An `MCP::Server` behind a bearer check on a `Cro::HTTP::Server`, bound to loopback, with a `start` that does not return until the endpoint has answered a request from itself.

  * [Selkie::MCP::Lifecycle](Selkie::MCP::Lifecycle) — the **owner**. One object that knows which endpoint should be running given what the user just asked for and what is already listening: it stops a server on the wrong port before it returns, starts the new one on a worker, and stops a start that was superseded while it bound rather than letting it install itself behind the user's back.

  * [Selkie::MCP::Token](Selkie::MCP::Token) — the bearer token: generate, persist, compare in constant time.

  * [Selkie::MCP::Test::Kit](Selkie::MCP::Test::Kit) — four tools (`echo`, `boom`, `slow`, `count`) that between them reach every branch of the bridge, for proving a consuming application's wiring without writing a real toolkit first.

The umbrella module, `Selkie::MCP`, is Pod and a version constant. It deliberately imports nothing — see [Keeping Cro off the boot path](#Keeping Cro off the boot path).

WRITING A TOOLKIT
=================

A toolkit is a class that `does Selkie::MCP::Toolkit`, holds whatever live objects its queries need, and registers tools in one method:

```raku
class My::App::Toolkit does Selkie::MCP::Toolkit {
    has $.workspace is required;

    method default-prefix(--> Str) { 'budget' }

    method register(Selkie::MCP::Registrar:D $registrar) {
        $registrar.tool: 'accounts',
            description => 'Every account, with its cleared and working balance.',
            params      => {
                include_closed => {
                    type        => 'boolean',
                    description => 'Include accounts that have been closed',
                },
            },
            query       => -> %args {
                my $closed = %args<include_closed> // False;
                { accounts => $!workspace.accounts(:$closed).map({ .to-hash }).List };
            };
    }
}
```

Three rules govern the `query` closure, and all three follow from **where** it runs — on the loop thread, synchronously, inside a store effect:

  * It may read anything the loop thread may read. That is the whole point: a workspace, a derived view, a database handle pinned to that thread. None of it is reachable from a Cro thread.

  * It must return **promptly**, and it must return **plain data** — a `Hash`, `List`, `Str`, `Numeric` or `Bool`. No `sleep`, no `await`, no `start`. The UI is not drawing while a query runs.

  * Throwing is fine, and is the normal way to say "you asked for something that does not exist". `die "no category $id"` reaches the model as an `isError` result carrying that sentence.

Naming
------

Tool names reach a model as part of its prompt, so give them prefixes that mean something: `budget_summary` is worth two characters more than `summary`. `default-prefix` is the toolkit's own answer; `$bridge.plug($kit, prefix => 'other')` overrides it, and `prefix => ''` turns prefixing off.

**Tool names and result keys are public API the moment a user configures a client against them.** Add; do not rename.

Parameter specs
---------------

A parameter is `{ type, description, required }`, and nothing else — an unrecognised key is an error rather than something silently dropped on the way to the input schema. `type` is one of `string`, `integer`, `number`, `boolean`, `array`, `object`.

Annotations
-----------

Every tool is declared `readOnlyHint => True, idempotentHint => True, destructiveHint => False, openWorldHint => False` unless it says otherwise, because that is what a Selkie app's tools overwhelmingly are. A tool that writes must say so:

```raku
$registrar.tool: 'archive',
    description => 'Archive the open document.',
    annotations => { readOnlyHint => False, destructiveHint => True },
    query       => -> %args { $!workspace.archive; { archived => True } };
```

Hosts read `readOnlyHint` and `idempotentHint` together as a licence to run a batch of such calls at once, so declare them only where they are true.

WIRING IT INTO AN APP
=====================

Three moments, and they are not the same moment.

At build time, on the loop thread
---------------------------------

Construct the bridge, register it on the store, plug the toolkits. This is cheap: nothing is listening, no port is taken, and no Cro is loaded.

```raku
my $bridge = Selkie::MCP::Bridge.new;
$bridge.register($store);          # must be on the loop thread
$bridge.plug(My::App::Toolkit.new(:$workspace));

my $mcp = Selkie::MCP::Lifecycle.new(
    :$bridge,
    name         => "myapp:{ $doc.name }",
    version      => My::App.version.Str,
    token-path   => $*HOME.add('.myapp/mcp-token'),
    instructions => { My::App::Mcp.instructions($workspace) },
);
```

Nothing is listening yet, no port is taken, and no Cro has been loaded.

When the user switches it on, or off, or moves it
-------------------------------------------------

One call, from one effect. `apply` takes what the user wants — enabled or not, on which port — and does whatever the difference between that and reality requires:

```raku
$store.reg-fx('mcp/apply', -> $st, %params {
    $mcp.apply($st, enabled => ?%params<enabled>,
                    port    => %params<port>.Int);
});

$store.reg-event-fx('mcp/started', -> %cofx, $ev {
    (db-merge => { app => { mcp => {
        status => 'running', url => $ev<url>, error => '',
    } } },);
});

$store.reg-event-fx('mcp/start-failed', -> %cofx, $ev {
    (db-merge => { app => { mcp => {
        status => 'error', error => $ev<error>, url => '',
    } } },);
});
```

Stopping is synchronous — a server on the wrong port is closed before `apply` returns, so the socket is free for whatever binds next. Starting is not: a bind, a Cro server and a self-probe are up to a couple of seconds, and a loop thread that spends them there is a UI that has stopped repainting. So a start runs on a worker and reports back the only way anything off the loop thread may — by dispatching.

**Do not hand-roll this with an `async` effect.** The reason it is a class is the race an effect pair cannot express: a toggle-off that arrives while a start is still binding has no effect to cancel, and the server it was starting comes up a second later with nobody holding a reference to it. [Selkie::MCP::Lifecycle](Selkie::MCP::Lifecycle) carries a generation counter through the worker for exactly that case.

On every exit path
------------------

```raku
LEAVE { $mcp.shutdown }
```

`shutdown` stops what is listening and waits — bounded — for what is still starting, because that worker is the only thing that can close the socket it is about to open. It never throws, it is safe to call twice, and it is safe on an application that never switched the server on.

Underneath, `Endpoint.stop` suspends the bridge first, so parked callers wake at once instead of waiting out their timeout on an application that has stopped ticking. Killing the process without stopping is safe too — the OS reclaims the socket. `stop` exists for the parked calls, not for the port.

Keeping Cro off the boot path
-----------------------------

`Selkie::MCP::Endpoint` is the only module here that loads Cro, and Cro is a heavy load. `Selkie::MCP::Lifecycle` therefore reaches it with a runtime `require`, the first time a user actually switches the server on, so an application that never does never pays for it.

That `require` runs on the thread that called `apply` and never on the worker: an in-process load racing another thread's normal execution is a known MoarVM crash class when the precompiled store is cold, and the thread it kills is the process. An application that builds its own endpoint instead should do the same:

```raku
# on the loop thread, before the worker is spawned
my \Endpoint = (require ::('Selkie::MCP::Endpoint'));
start { Endpoint.new(:$bridge, |%settings).start }
```

The return value of `require` is captured rather than looked up again with `::('…')`, because a `use` of one module in this distribution installs a package stub that a later runtime lookup of another resolves against and never finds.

`Selkie::MCP`, `Selkie::MCP::Bridge`, `Selkie::MCP::Lifecycle`, `Selkie::MCP::Registrar`, `Selkie::MCP::Toolkit` and `Selkie::MCP::Token` are all safe to `use` at boot.

CONNECTING CLAUDE CODE
======================

The endpoint speaks 2026-07-28 Streamable HTTP, which is what `claude mcp add --transport http` talks:

```bash
claude mcp add --transport http myapp http://127.0.0.1:7440/mcp \
    --header "Authorization: Bearer $(cat ~/.myapp/mcp-token)"

claude mcp list
claude -p 'summarise what myapp currently has open'
```

Two things are worth knowing:

  * **One entry per document.** If the application can have two documents open at once, run one endpoint per document on its own port and register each separately — `myapp-household` on 7440, `myapp-company` on 7441. Give each `Selkie::MCP::Endpoint` a `name` that identifies the document, since identical tool names across two servers are told apart by the server name.

  * **The application must be running.** The endpoint lives inside it. When the app is closed, the client gets a connection refused; when the app is running but wedged, calls come back as `isError` results naming the timeout rather than hanging.

Removing it again:

```bash
claude mcp remove myapp
```

THREADING AND LATENCY
=====================

Every query runs on the Selkie loop thread, one at a time, inside the tick that processed its event. Two consequences:

  * **The first call after a quiet period can wait about 250 ms.** Selkie's idle ladder floors at 4 Hz and nothing wakes the loop on a cross-thread dispatch, so a dispatch that arrives just after a tick waits for the next one. Store activity lifts the loop back to 30 Hz, so follow-up calls are answered in tens of milliseconds. Agents make bursts of calls, so this is felt once per burst — and a heartbeat to remove it would cost battery all day.

  * **A slow query stalls the UI.** There is no way around that; it is the same thread. `Selkie::MCP::Bridge` bounds the damage with a `$.timeout` (10 seconds by default) after which the caller is told, and a `$.max-in-flight` cap (4) so a burst of calls is refused fast rather than queued into a slow timeout. Neither makes a slow query fast: keep queries to reads of already-computed state.

SECURITY
========

  * **Loopback.** The endpoint binds `127.0.0.1`. If you need it reachable from elsewhere, put a reverse proxy with TLS in front and make that a deliberate decision with a configuration file behind it.

  * **A bearer token.** `127.0.0.1` is not a permission boundary — every process running as the user can reach it. `Selkie::MCP::Token` generates 32 CSPRNG bytes on first run, stores them `0600`, and the endpoint compares the offered token in constant time.

  * **An Origin check.** `MCP::Server::HTTP` refuses non-loopback origins underneath, which is what stops a web page the user has open from posting to the port behind their back.

The accepted limit is a process running as the same user that can read the token file. That is a single-user loopback design's own boundary.

RESULT ENCODING
===============

Whatever a query returns is encoded into an MCP tool result:

  * A **Hash** becomes `content` (its sorted-key JSON) **and** `structuredContent` (the typed data).

  * A **List** becomes `content` (its JSON) alone — `structuredContent` is defined as an object.

  * A **Str** becomes `content`, verbatim.

  * A **Numeric** or **Bool** becomes `content`, stringified.

  * A query that **threw** becomes `content` (the exception's message) plus `isError => True`.

Prefer a Hash. A client that understands `structuredContent` gets typed data, and one that does not still gets readable JSON.

TESTING YOUR WIRING
===================

`Selkie::MCP::Test::Kit` ships in `lib/` rather than in `t/` so a consuming application can plug it in and prove its own store ticks, its own endpoint authenticates and its own client can reach it, before any real toolkit exists:

```raku
use Test;
use Selkie::Store;
use Selkie::MCP::Bridge;
use Selkie::MCP::Test::Kit;

my $store  = Selkie::Store.new;
my $bridge = Selkie::MCP::Bridge.new(timeout => 1);
$bridge.register($store);
$bridge.plug(Selkie::MCP::Test::Kit.new);

# A worker asks; this thread plays the loop thread.
my $call = start { $bridge.ask('kit_echo', %( text => 'hi' )) };
$store.tick until $call.status !~~ Planned;

is-deeply $call.result<structuredContent>.Hash, { text => 'hi' },
    'the round trip works';

done-testing;
```

`kit_boom` dies, `kit_slow` sleeps on the loop thread (for driving a timeout), and `kit_count` counts up (for proving calls are serialised).

A real toolkit needs none of this to be tested: hand it a bare `Selkie::MCP::Registrar` and assert on `.entries`.

TROUBLESHOOTING
===============

  * **`start` dies naming the port.** Something else is listening — often the same application's other window. The message names the port; choose another. The pre-bind check is deliberately done before anything expensive, and a failed `start` leaves nothing listening.

  * **`start` dies saying the endpoint never answered a discovery request.** It bound the port but could not answer through itself. The Cro server is stopped before the exception leaves, so nothing is left half up.

  * **Every call comes back "the app did not answer within 10s".** The loop thread is not ticking — the application is wedged, or the bridge was registered on a store that nothing runs.

  * **Every call comes back "the MCP bridge is suspended".** `stop` ran and `start` has not. `start` resumes the bridge as its first step.

  * **The client gets 401.** The token in the client's header is not the one in the token file. Re-add the server with the current file contents; tokens are compared byte for byte, case included.

  * **The first call of a session feels slow.** Expected: see [THREADING AND LATENCY](#THREADING AND LATENCY).

SEE ALSO
========

  * [Selkie](https://github.com/m-doughty/Selkie) — the TUI framework this exposes

  * [MCP::Server](https://github.com/m-doughty/MCP-Server) — the server framework the endpoint is built on

  * [MCP::Client](https://github.com/m-doughty/MCP-Client) — the client used in this distribution's end-to-end tests

AUTHOR
======

Matt Doughty <matt@apogee.guru>

COPYRIGHT AND LICENSE
=====================

Copyright 2026 Matt Doughty

This library is free software; you can redistribute it and/or modify it under the Artistic License 2.0.

