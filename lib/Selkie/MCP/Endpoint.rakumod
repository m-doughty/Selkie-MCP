=begin pod

=head1 NAME

Selkie::MCP::Endpoint - the loopback HTTP server that puts a bridge on the wire

=head1 SYNOPSIS

=begin code :lang<raku>

use Selkie::MCP::Bridge;
use Selkie::MCP::Endpoint;
use Selkie::MCP::Test::Kit;
use Selkie::MCP::Token;
use Selkie::Store;

my $store  = Selkie::Store.new;
my $bridge = Selkie::MCP::Bridge.new;
$bridge.register($store);
$bridge.plug(Selkie::MCP::Test::Kit.new);

my $endpoint = Selkie::MCP::Endpoint.new(
    :$bridge,
    name         => 'myapp',
    version      => '1.0.0',
    instructions => 'Read-only. Money is in integer pence.',
    token        => load-or-create($*HOME.add('.myapp/mcp-token')),
    port         => 7440,
);

# Returns only once the endpoint has answered a request from itself.
$endpoint.start;
say $endpoint.url;          # http://127.0.0.1:7440/mcp
say $endpoint.running;      # True

# ...the app runs, ticking its store, answering calls...

$endpoint.stop;
say $endpoint.running;      # False

# And the same object starts again, on the same port or another one.
$endpoint.start;
$endpoint.stop;

=end code

Point an MCP client at it:

=begin code
claude mcp add --transport http myapp http://127.0.0.1:7440/mcp \
    --header "Authorization: Bearer $(cat ~/.myapp/mcp-token)"
=end code

=head1 DESCRIPTION

The network half of L<Selkie::MCP>: an L<MCP::Server> whose every tool
handler calls C«$bridge.ask», mounted behind a bearer check on a
C<Cro::HTTP::Server> bound to loopback.

It is the only module in this distribution that loads Cro, and that is
deliberate. Cro is a heavy load — several hundred milliseconds on a cold
start — so an app that wants a fast start should reach this module with
C<require>, inside the worker that actually starts the server, and never
at boot:

=begin code :lang<raku>
# In a Selkie `async` effect, off the loop thread:
require Selkie::MCP::Endpoint;
my $endpoint = ::('Selkie::MCP::Endpoint').new(:$bridge, |%settings);
$endpoint.start;
=end code

=head2 What start does, in order

C<start> is deliberately B<not> "call C<.start> and hope". Five steps,
and it does not return until the last one has succeeded:

=item 1. B<Resume the bridge.> A previous C<stop> suspended it; a
started endpoint whose bridge still refuses every call would be a
server that answers C<isError> to everything.

=item 2. B<Pre-bind check.> A throwaway C<IO::Socket::INET> listener is
opened on the host and port and closed immediately. This is the only
way to find out that the port is taken and say so B<synchronously>, in a
message naming the port. Cro reports a bind failure asynchronously, on
a supply nobody is awaiting, and the alternative — probing for an
answer — cannot tell "my server" from "the other window's server on the
same port", which is the exact mistake a user running two documents will
make.

=item 3. B<Build the catalog.> One C<MCP::Server> tool per
C«$bridge.tools» entry, each handler a closure over the bridge. The
bridge returns a complete MCP result C<Hash>, which C<MCP::Server>
passes through verbatim, so the encoding decision is made once, in the
bridge, and not again here.

=item 4. B<Mount and listen.> C«MCP::Server::HTTP».C<routes> included
inside our own C<route> block, behind a C<before> that answers C<401> to
anything without the right bearer token, on our own
C<Cro::HTTP::Server>. C<.routes> and not C<.start>: the surrounding
server owns the listener.

=item 5. B<Probe.> A real C<server/discover> request, over HTTP, with
the token, retried every 100 ms for up to two seconds, until one comes
back C<200> naming this server. Only then is C<running> True.

That last step is what makes C<running> mean something. Without it,
"started" means "we called a method", and a UI that says C<running on
port 7440> on the strength of that is lying to the user roughly as often
as ports are contended.

=head2 Authentication

Every request must carry C«Authorization: Bearer <token>». The scheme
is matched case-insensitively, as RFC 7235 requires; the token itself is
compared with L<Selkie::MCP::Token>'s C<constant-time-eq>, so a wrong
token takes the same time to reject whatever its leading characters are.
Anything that fails gets C<401> and never reaches the MCP endpoint at
all.

That check is the reason the endpoint mounts C<.routes> rather than
running C<MCP::Server::HTTP> itself: the C<before> block has to see the
request first.

L<MCP::Server::HTTP> adds a C<Origin> check of its own underneath —
loopback origins and no-origin are allowed, everything else refused —
which is what stops a web page the user has open from posting to the
port behind their back.

=head2 Stopping, and starting again

C<stop> suspends the bridge B<first>, so every parked call is broken
immediately rather than waiting out its timeout on a UI that may already
have stopped ticking, and then closes the Cro listener with a three
second budget. It is a no-op on an endpoint that is not running, so a
C<LEAVE> can call it unconditionally:

=begin code :lang<raku>
LEAVE { .stop with $endpoint }
=end code

The same object can be started again afterwards, on the same port or a
different one — an app that lets the user change the port in a settings
dialog does exactly that, and the restart cycle is covered by this
distribution's own tests.

Killing the process without stopping is safe too: the OS reclaims the
socket. The reason C<stop> exists is the parked calls, not the port.

=head1 ERRORS

=item C<new> dies on a port outside C«1..65535», an empty or
whitespace-bearing token (which would make the C<Authorization> header
unparseable), an empty host, name, version or path.
=item C<start> dies when the endpoint is already running, when the port
cannot be bound (naming the port and the underlying reason), and when
the self-probe never succeeds (naming host and port, and the last error
seen). A failed probe stops the Cro server it started, so a failed
C<start> leaves nothing listening.
=item C<stop> does not die. An endpoint that is not running is left
alone, and a Cro server that will not close inside three seconds is
abandoned rather than waited on forever.

Every message is a single line, ready for a status bar or a log. An OS
reason quoted inside one is folded onto it: Winsock's text ends in CRLF,
which would otherwise split the message in two.

=head1 SEE ALSO

=item L<Selkie::MCP::Bridge> — where the answers come from
=item L<Selkie::MCP::Token> — the token, and the comparison
=item L<MCP::Server::HTTP> — the transport this mounts
=item L<Selkie::MCP> — the umbrella, and the place to start reading

=end pod

use JSON::Fast;

use Cro::HTTP::Client;
use Cro::HTTP::Router;
use Cro::HTTP::Server;
use MCP::Server;
use MCP::Server::HTTP;
use MCP::Server::Protocol;

use Selkie::MCP::Bridge;
use Selkie::MCP::Token;

unit class Selkie::MCP::Endpoint;

# How long the self-probe keeps trying, and how long it waits between
# attempts. Two seconds is generous for a loopback listener that has
# already bound; the retry exists because `Cro::HTTP::Server.start`
# returns before the listener is necessarily accepting.
my constant PROBE-BUDGET   = 2;
my constant PROBE-INTERVAL = 0.1;

# How long `stop` waits for Cro to close its listener before giving up
# on waiting. Cro's own stop is synchronous, so this bound only matters
# when something is wedged -- but "only when something is wedged" is
# exactly when an unbounded wait is unacceptable.
my constant STOP-BUDGET = 3;

# An OS error message folded onto one line. Winsock's text ends in CRLF and
# the socket layer passes it through verbatim, so on Windows a bind failure
# arrived as two lines -- one of them blank -- inside an error that is shown
# on a single status line and logged as one.
my sub one-line(Str() $s --> Str:D) { $s.words.join(' ') }

# An Authorization header, split into scheme and credentials. The scheme
# is case-insensitive per RFC 7235; the credentials are whatever is
# left, and are compared in constant time.
my regex authorization { ^ \s* $<scheme>=(\S+) \s+ $<value>=(\S+) \s* $ }

#| The bridge whose tools this endpoint publishes. Registered on a store
#| and plugged with toolkits before C<start> reads C<.tools>.
has Selkie::MCP::Bridge:D $.bridge is required;

#| The server name an MCP client sees. Make it identify the B<document>,
#| not just the application -- C<myapp:household> rather than C<myapp> --
#| because a user running two windows will configure two servers and has
#| to be able to tell them apart in their client's tool list.
has Str:D $.name is required;

#| Reported as C<serverInfo.version>. The app's version, normally.
has Str:D $.version = '0.1.0';

#| Free text handed to the model before it calls anything: units,
#| conventions, which tool to call first, and whether this is read-only.
#| Worth writing properly -- it is the difference between an agent that
#| guesses at your keys and one that does not.
has Str $.instructions;

#| The bearer token every request must carry. See L<Selkie::MCP::Token>.
has Str:D $.token is required;

#| The interface to bind. Loopback, and there is no good reason to
#| change it: see L<Selkie::MCP>'s "Security".
has Str:D $.host = '127.0.0.1';

#| The TCP port. Required, because a default would be a port two apps
#| would fight over.
has Int:D $.port is required;

#| The path the endpoint answers on. Normalised: leading and trailing
#| slashes are stripped, so C<'/mcp/'> and C<'mcp'> are the same
#| endpoint and C<url> is well formed either way.
has Str:D $.path = 'mcp';

# start/stop are mutually exclusive; $!running is read without the lock
# so a UI thread asking "is it up?" never waits on a start in progress.
has Lock $!lock = Lock.new;
has Bool $!running = False;
has $!cro;

submethod TWEAK(--> Nil) {
	die "Selkie::MCP::Endpoint port must be between 1 and 65535, got "
	  ~ "{$!port}. Port 0 would let the OS choose one nobody could then "
	  ~ "find out."
		unless 1 <= $!port <= 65535;

	die "Selkie::MCP::Endpoint host must not be empty."
		unless $!host.trim.chars;

	die "Selkie::MCP::Endpoint name must not be empty: it is how a client "
	  ~ "tells this server apart from every other one it is configured with."
		unless $!name.trim.chars;

	die "Selkie::MCP::Endpoint version must not be empty."
		unless $!version.trim.chars;

	# A token with whitespace in it cannot travel in an Authorization
	# header, and an empty one would make `Bearer ` (with nothing after
	# it) valid -- which is to say, no authentication at all.
	die "Selkie::MCP::Endpoint token must be a non-empty run of printable "
	  ~ "ASCII with no spaces: it travels verbatim in an Authorization "
	  ~ "header. Use Selkie::MCP::Token's load-or-create."
		unless $!token ~~ / ^ <[\x21..\x7E]>+ $ /;

	$!path = $!path.split('/').grep(*.chars > 0).join('/');
	die "Selkie::MCP::Endpoint path must name at least one path segment; "
	  ~ "got something that normalises to nothing."
		unless $!path.chars;
}

#|( Where this endpoint can be reached.

        say $endpoint.url;      # http://127.0.0.1:7440/mcp

    Defined whether or not the endpoint is running -- it is a function
    of the configuration, and a settings dialog wants to show it before
    the user has switched anything on. )
method url(--> Str:D) { "http://{$!host}:{$!port}/{$!path}" }

#| True once C<start> has proved the endpoint answers, and False again
#| the moment C<stop> begins. Cheap and lock-free: safe to call from the
#| loop thread every frame.
method running(--> Bool:D) { $!running }

method gist(--> Str:D) {
	"Selkie::MCP::Endpoint<{self.url}, {$!running ?? 'running' !! 'stopped'}>";
}

#|( Bind, mount, and do not return until the endpoint has answered a
    C<server/discover> request from itself.

    Safe from any thread, and B<better off> the loop thread: building
    the catalog, binding a socket and probing it takes long enough to
    drop frames. A Selkie C<async> effect is the natural home:

        async => {
            work       => { $svc.start-endpoint($port) },
            on-success => 'mcp/started',
            on-failure => 'mcp/start-failed',
        }

    Nothing here touches the store except through C«Bridge.ask», which
    goes via C<dispatch>, so being off the loop thread is not merely
    tolerated -- it is the intended arrangement.

    See L<#What start does, in order> for the five steps and
    L<#ERRORS> for the three ways it dies. )
method start(--> Nil) {
	$!lock.protect: { self!start-locked }
}

#|( Stop listening and wake every parked call.

    A no-op when not running, so it is safe to call unconditionally from
    a C<LEAVE> or a settings handler that does not track state itself.
    Never throws. )
method stop(--> Nil) {
	$!lock.protect: { self!stop-locked }
}

# --- The locked halves ---

method !start-locked(--> Nil) {
	die "The MCP endpoint for '{$!name}' is already running at {self.url}."
		if $!running;

	# 1. A previous stop suspended the bridge. An endpoint that listened
	# but answered "the MCP endpoint is stopping" to every call would be
	# the worst of both.
	$!bridge.resume;

	# 2. Definitive, synchronous, and before anything expensive.
	self!check-port;

	# 3 + 4.
	my $cro = Cro::HTTP::Server.new(
		host        => $!host,
		port        => $!port,
		application => self!application,
	);
	$cro.start;
	$!cro = $cro;

	# 5. Only a real answer counts.
	my $probe-error = self!probe;
	if $probe-error.defined {
		self!close-cro;
		die "The MCP endpoint for '{$!name}' bound {$!host}:{$!port} but never "
		  ~ "answered a discovery request: $probe-error";
	}

	$!running = True;
}

method !stop-locked(--> Nil) {
	return unless $!running;

	# Bridge first: a Cro thread parked on a store that is about to stop
	# ticking would otherwise wait out the full timeout for an answer
	# that is never coming.
	$!bridge.suspend('the MCP endpoint is stopping');

	self!close-cro;
	$!running = False;
}

#|( Close the Cro server, with a bound. Cro's own C<stop> is synchronous
    (it closes the pipeline tap), so the C<start> here is not about
    concurrency but about the bound: a close that wedges must not take
    the app down with it. Never throws -- a server that was never
    started, or that has already gone, is a thing to shrug at during
    shutdown. )
method !close-cro(--> Nil) {
	my $cro = $!cro;
	$!cro = Nil;
	return without $cro;

	my $closed = start { $cro.stop };
	await Promise.anyof($closed, Promise.in(STOP-BUDGET));
	# Broken (StopWithoutStart) or still running: neither is worth
	# taking a shutdown path down for, and neither leaves us holding
	# anything -- $!cro is already Nil.
	CATCH { default { } }
}

#|( Prove the port is free by taking it, briefly.

    An C<IO::Socket::INET> listener rather than a connect probe on
    purpose: a connect that succeeds tells you something is there, not
    whether it is B<yours>, and a user running two documents on one port
    would be told "it works" by their own other window. )
method !check-port(--> Nil) {
	my $probe = try IO::Socket::INET.new(
		:listen, localhost => $!host, localport => $!port,
	);
	unless $probe.defined {
		my $why = one-line(($! andthen .message) // 'the address could not be bound');
		die "The MCP endpoint cannot listen on {$!host}:{$!port}: port "
		  ~ "{$!port} is already in use ($why). Choose another port.";
	}
	# Closed at once: this was a question, not a reservation.
	try $probe.close;
}

#|( The Cro application: a bearer check, then the MCP endpoint.

    C<.routes> and not C<.start> -- the surrounding C<Cro::HTTP::Server>
    owns the listener, and the whole point of mounting is that our
    C<before> block sees the request first. )
method !application() {
	my $expected = $!token;
	my $mcp = MCP::Server::HTTP.new(
		server => self!build-server,
		host   => $!host,
		port   => $!port,
		path   => $!path,
	);

	route {
		before {
			my $offered = request.header('Authorization') // '';
			my $match   = $offered ~~ &authorization;
			# The scheme is case-insensitive (RFC 7235) and is not
			# secret, so it is compared normally; the credential is
			# compared in constant time.
			my $ok = $match
				&& ~$match<scheme>.lc eq 'bearer'
				&& constant-time-eq(~$match<value>, $expected);
			unless $ok {
				response.status = 401;
				content 'application/json', { error => 'unauthorized' };
			}
		}

		include $mcp.routes;
	}
}

#|( An C<MCP::Server> carrying one tool per bridge entry.

    Every handler returns whatever C«$bridge.ask» returned, which is a
    complete MCP tool result C<Hash>. C<MCP::Server> passes a C<Hash>
    return through verbatim, so C<isError>, C<content> and
    C<structuredContent> are all decided in one place -- the bridge --
    and this layer adds nothing to them. )
method !build-server(--> MCP::Server:D) {
	my $server = MCP::Server.new(
		name => $!name, version => $!version, instructions => $!instructions,
	);

	my $bridge = $!bridge;
	for $bridge.tools -> %tool {
		# Declared inside the loop so each closure captures its own
		# container rather than one shared with the next iteration.
		my $tool-name   = %tool<name>;
		my %params      = %tool<params>.Hash;
		my %annotations = %tool<annotations>.Hash;

		$server.tool: $tool-name,
			description => %tool<description>,
			:%params,
			:%annotations,
			handler => -> :%args { $bridge.ask($tool-name, %args) };
	}

	$server;
}

#|( Ask ourselves for a discovery document until one comes back naming
    us. Returns C<Str> (undefined) on success, or a description of the
    last failure.

    C<server/discover> is the protocol's bootstrap probe: it is the one
    method answerable without a body C<_meta> protocol version, which is
    what lets a client that has never spoken to this server ask it
    anything at all. It still needs the routing headers -- the modern-era
    transport requires C<Mcp-Method> on every request and matches it
    against the body's method. )
method !probe(--> Str) {
	my %body =
		jsonrpc => '2.0',
		id      => 'selkie-mcp-probe',
		method  => 'server/discover';

	my $client = Cro::HTTP::Client.new(:!persistent);
	my $deadline = now + PROBE-BUDGET;
	my Str $last = 'no attempt completed';

	loop {
		$last = self!probe-once($client, %body);
		return Str without $last;
		last if now >= $deadline;
		sleep PROBE-INTERVAL;
	}

	$last;
}

#|( One probe attempt. Returns C<Str> (undefined) when the endpoint
    answered as itself, and otherwise a one-line description of what
    went wrong, for the caller to report if it runs out of attempts. )
method !probe-once($client, %body --> Str) {
	my $response;
	{
		# Cro breaks the response Promise on any non-2xx, so a 401 (a
		# token that does not match itself -- possible only if something
		# is very wrong) and a connection refused arrive the same way.
		CATCH { default { return "{.^name}: {one-line(.message)}" } }

		$response = await $client.post(
			self.url,
			content-type => 'application/json',
			body         => to-json(%body, :!pretty),
			headers      => [
				'Accept'               => 'application/json',
				'Authorization'        => "Bearer {$!token}",
				'MCP-Protocol-Version' => MODERN-PROTOCOL-VERSION,
				'Mcp-Method'           => 'server/discover',
			],
		);

		return "HTTP {$response.status}" unless $response.status == 200;

		# Decoded here rather than through .body: the charset a
		# Cro::HTTP::Response guesses is not always the one the body is
		# in, and this body is always UTF-8 JSON.
		my $text = (await $response.body-blob).decode('utf-8');
		my %parsed = from-json($text);

		my $reported = %parsed<result><_meta>{META-SERVER-INFO}<name>;
		return "the endpoint answered as {$reported.raku}, not {$!name.raku}"
			unless $reported.defined && $reported eq $!name;
	}

	Str;
}
