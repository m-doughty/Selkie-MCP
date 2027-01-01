=begin pod

=head1 NAME

Selkie::MCP - let an MCP client ask a running Selkie app about its live state

=head1 SYNOPSIS

=begin code :lang<raku>

use Selkie::MCP::Bridge;
use Selkie::MCP::Endpoint;
use Selkie::MCP::Registrar;
use Selkie::MCP::Token;
use Selkie::MCP::Toolkit;

#| Everything this app is willing to say about what it currently has open.
class My::App::Toolkit does Selkie::MCP::Toolkit {
    has $.workspace is required;

    method default-prefix(--> Str) { 'budget' }

    method register(Selkie::MCP::Registrar:D $registrar) {
        $registrar.tool: 'summary',
            description => 'Money left to assign and how much is overspent.',
            query       => -> %args { $!workspace.summary };
    }
}

# --- while the app is being built, on the loop thread ---
my $bridge = Selkie::MCP::Bridge.new;
$bridge.register($store);
$bridge.plug(My::App::Toolkit.new(:$workspace));

# --- when the user turns the server on ---
my $endpoint = Selkie::MCP::Endpoint.new(
    :$bridge,
    name    => 'myapp',
    version => '1.0.0',
    token   => load-or-create($*HOME.add('.myapp/mcp-token')),
    port    => 7440,
);
$endpoint.start;
say $endpoint.url;                    # http://127.0.0.1:7440/mcp

# --- and when they turn it off, or the app quits ---
$endpoint.stop;

=end code

=head1 DESCRIPTION

A L<Selkie|https://github.com/m-doughty/Selkie> application knows things
no file on disk does: which budget is open, what the filter is set to,
what the recompute just produced. C<Selkie::MCP> puts a
L<Model Context Protocol|https://modelcontextprotocol.io> server in
front of that, over loopback HTTP, so an agent — Claude Code, or
anything else that speaks MCP — can ask.

    claude mcp add --transport http myapp http://127.0.0.1:7440/mcp \
        --header "Authorization: Bearer $(cat ~/.myapp/mcp-token)"

The design problem it solves is a threading one. Every interesting
answer lives on the Selkie loop thread; every MCP request arrives on a
Cro thread; and C<Selkie::Store.dispatch> is the only store method that
may cross between them. So the work is split in two, and the split is
the reason the distribution has the shape it does.

=head2 The six modules

=item L<Selkie::MCP::Toolkit> — the role B<an application writes>. A
bundle of tools, each a name, a description, a parameter spec and a
query closure. Pulls in nothing but the registrar: no MCP, no Cro, no
sockets, so a toolkit is unit-testable on its own.

=item L<Selkie::MCP::Registrar> — what a toolkit registers into.
Applies the prefix, validates names, parameters and annotations at
registration, and hands back immutable snapshots.

=item L<Selkie::MCP::Bridge> — the B<store side>, and the rendezvous.
Parks a call, dispatches an event, and lets the loop thread run the
query inside an effect. Has no idea HTTP exists, which is what makes it
testable with a bare C<Selkie::Store> and a C<tick>.

=item L<Selkie::MCP::Endpoint> — the B<network side>. An
L<MCP::Server> behind a bearer check on a
L<Cro::HTTP::Server>, bound to loopback, with a start that does not
return until the endpoint has answered a request from itself.

=item L<Selkie::MCP::Lifecycle> — the B<owner>. One object that holds
whichever endpoint is meant to be running, starts one on a worker,
stops one before C<apply> returns, and refuses to let a start that was
superseded while it bound install itself behind the user's back.

=item L<Selkie::MCP::Token> — the bearer token: generate, persist,
compare in constant time.

Plus L<Selkie::MCP::Test::Kit>, four tools that exercise every path
through the bridge, for proving a consuming app's wiring.

B<This module deliberately loads none of them.> It is documentation and
a version constant. In particular it does not C<use>
L<Selkie::MCP::Endpoint>, which is the only one that pulls in Cro: an
app that loads Cro at start-up pays for it at every start-up, whether or
not the user ever turns the server on. Load the endpoint when it is
about to be used — C<require> it inside the worker that starts it — and
cold start is untouched.

=head2 Wiring it into an app

Three moments, and they are not the same moment:

=item B<At build time>, on the loop thread: construct the bridge,
C<register> it on the store, C<plug> the toolkits. This is cheap —
nothing is listening yet, no port is taken, and no Cro is loaded.

=item B<When the server is switched on>: hand the wanted settings to
L<Selkie::MCP::Lifecycle>C<.apply>, from an effect. It stops whatever is
listening on the wrong port before it returns and starts the new one on
a worker, because building an C<MCP::Server>, binding a socket and
probing it takes long enough to drop frames. The outcome comes back as
an event.

=item B<When it is switched off, and on every exit path>: the same
C<apply> with C«enabled => False», and C<shutdown> from a C<LEAVE>
around the app's run loop — because "the app returned" has more than one
route, and a start that is still binding on one of them is the only
thing that can close the socket it is about to open.

=head2 Security

The endpoint binds C<127.0.0.1> and requires a bearer token. Both
matter, and neither is optional:

=item B<Loopback> keeps it off the network. There is no C<:host> value
this module recommends other than a loopback one; if you need it
reachable from elsewhere, put a reverse proxy with TLS in front and let
that be a deliberate decision with a configuration file behind it.

=item B<The token> keeps other local processes out. C<127.0.0.1> is not
a permission boundary — every process running as the user can reach it,
and so can any web page the user has open.

=item B<The C<Origin> check> that L<MCP::Server::HTTP> performs is the
third leg: it is what stops a browser page from posting to the port
behind the user's back.

The accepted limit is a process running as the same user that can read
the token file. That is a single-user loopback design's own boundary,
and the token file is created C<0600> to keep everything else out.

=head2 Latency

The first call after the app has been idle can wait up to about 250 ms
before the loop thread even sees it: Selkie's idle ladder floors at 4 Hz
and nothing wakes the loop on a cross-thread dispatch. Store activity
lifts the loop back to 30 Hz, so follow-up calls are answered in tens of
milliseconds. Agents make bursts of calls, so this is felt once per
burst and is not worth a heartbeat that would cost battery all day.

=head1 SEE ALSO

=item L<Selkie::MCP::Bridge>, L<Selkie::MCP::Endpoint>,
L<Selkie::MCP::Lifecycle>, L<Selkie::MCP::Registrar>,
L<Selkie::MCP::Test::Kit>, L<Selkie::MCP::Token>,
L<Selkie::MCP::Toolkit>
=item L<MCP::Server> — the server framework the endpoint is built on
=item L<Selkie> — the TUI framework this exposes

=head1 AUTHOR

Matt Doughty

=head1 COPYRIGHT AND LICENSE

Copyright 2026 Matt Doughty

This library is free software; you can redistribute it and/or modify it
under the Artistic License 2.0.

=end pod

unit module Selkie::MCP;

#| This distribution's version, for an app that wants to report what it
#| was built against. Kept in step with C<META6.json> by
#| C<t/07-distribution.rakutest>, which fails when the two disagree.
our constant VERSION = v0.2.0;
