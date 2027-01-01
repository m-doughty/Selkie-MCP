=begin pod

=head1 NAME

Selkie::MCP::Lifecycle - one owner for the endpoint an app starts, stops and moves

=head1 SYNOPSIS

=begin code :lang<raku>

use Selkie::Store;
use Selkie::MCP::Bridge;
use Selkie::MCP::Lifecycle;

# --- while the app is being built, on the loop thread ---
my $bridge = Selkie::MCP::Bridge.new;
$bridge.register($store);
$bridge.plug(My::App::Toolkit.new(:$workspace));

my $mcp = Selkie::MCP::Lifecycle.new(
    :$bridge,
    name         => "myapp:{ $doc.name }",
    version      => My::App.version.Str,
    token-path   => $*HOME.add('.myapp/mcp-token'),
    # Read on the loop thread, at every start, so the prose a model
    # sees describes the document as it is now.
    instructions => { My::App::Mcp.instructions($workspace) },
);

# --- the handler bundle: one effect, two events ---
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

# --- the settings dialog's save ---
$store.reg-event-fx('mcp/settings-saved', -> %cofx, $ev {
    my Bool $enabled = ?$ev<enabled>;
    my Int  $port    = $ev<port>.Int;
    (
        (db-merge => { app => { mcp => {
            status => ($enabled ?? 'starting' !! 'off'), error => '',
        } } }),
        ('mcp/apply' => %( :$enabled, :$port )),
    );
});

# --- what the process itself says, for diagnostics ---
$mcp.status;        # { running => True, port => 7440,
                    #   url => 'http://127.0.0.1:7440/mcp' }

# --- and on every exit path ---
LEAVE { $mcp.shutdown }

=end code

A test drives the whole lifecycle without opening a socket, by handing
in its own endpoint and its own token:

=begin code :lang<raku>

my @ports;
my $mcp = Selkie::MCP::Lifecycle.new(
    :$bridge, name => 'test', token-path => $tmp.add('token'),
    token-loader     => -> $path { 'deadbeef' },
    endpoint-factory => -> %opts {
        @ports.push(%opts<port>);
        FakeEndpoint.new(|%opts);       # .start .stop .running .url
    },
);

=end code

=head1 DESCRIPTION

L<Selkie::MCP::Endpoint> is one server on one port. This is the object
that decides B<which> server should be running, given what the user has
just asked for and what is already listening: starting one, stopping
one, moving one to another port, and making sure that none of those can
leave a listener behind that nothing holds a reference to.

Every application that lets a user switch an MCP server on needs exactly
this, and needs it to be exactly right, because the failure it prevents
is invisible until the next start: a port held open by a process that
believes it released it.

=head2 One owner

Everything about the endpoint -- is one running, is one starting, on
which port, stop that one, start this one -- happens B<here>, under one
lock, and the store only ever mirrors the result. The alternative shape
(the handler returns a stop effect, then a start effect, and the store
sequences them) reads tidier and is wrong: a toggle-off arriving while a
start is still binding has no effect to cancel, and the server it was
starting comes up a second later with nobody holding a reference to it.

So C<apply> is the whole vocabulary. It takes what the user wants --
enabled or not, on which port -- and does whatever the difference
between that and reality requires:

=item B<Stopping is synchronous.> An endpoint on the wrong port, or on
      any port when the answer is "off", is stopped B<before C<apply>
      returns> (bounded at three seconds by the endpoint itself). That
      is what makes "off" mean off the moment the dialog is saved, and
      what guarantees the socket is free before anything tries to bind
      it again.
=item B<Starting is not.> A bind, a Cro server and a self-probe are up
      to a couple of seconds, and a loop thread that spends them here is
      a UI that has stopped repainting. So a start runs on a worker, and
      the answer comes back the only way anything off the loop thread
      may say anything: as a C<dispatch>.

=head2 Generations, and the start that was superseded

Every C<apply> that changes what is wanted bumps a generation counter,
and a start worker carries the generation it was spawned under. When it
finishes, it installs its endpoint B<only if that generation is still
current>. If it is not -- the user switched the server off, or moved it
to another port, while the previous start was still binding -- the
worker stops the endpoint it just started and dispatches nothing at all.

That is the whole race, and it is worth being explicit about what the
alternative looks like: without it, "enable on 7440, change your mind,
disable" leaves a server on 7440 for the rest of the session, and the
status line says C<off>.

C<shutdown> is the same mechanism used once more: bump the generation so
nothing in flight can install itself, stop what is listening, and wait
(bounded by C<$.worker-budget>) for any worker still starting -- because
that worker is now the only thing that can close the socket it is about
to open.

=head2 What runs where

=item B<The calling thread -- in practice the loop thread> -- C<apply>
      and C<shutdown>. C<apply> is written to be called from a store
      effect and returns without waiting for a start; C<shutdown> is
      written to be called from a C<LEAVE> and does wait, because there
      is nothing left to keep repainting for.
=item B<The calling thread, inside C<apply>> -- the C<&.instructions>
      callable, and the one-off C<require> of L<Selkie::MCP::Endpoint>.
      Both are there so that no worker ever reads application state or
      loads a module. See L<#Why the endpoint is loaded late>.
=item B<A worker thread> -- reading the token, building the endpoint,
      C<start>ing it, and the C<dispatch> that reports the outcome.
      Nothing else.
=item B<Either> -- C<status>, which takes the lock.

The one rule an application has to keep is the one Selkie already
imposes: B<the only thing a worker may do to a store is C<dispatch>>,
and that is all this class does from one.

=head2 The two events

A start reports back by dispatching into the store C<apply> was given.
The names are configurable (C<$.started-event>, C<$.failed-event>); the
payloads are not:

=item C«started-event» -- C«url => Str, port => Int». The URL is the
      endpoint's own C<.url>, so a handler never has to rebuild it out
      of a host, a port and a path and get one of them wrong.
=item C«failed-event» -- C«error => Str, port => Int». The message is
      whatever failed, verbatim: the endpoint's "port 7440 is already in
      use (...). Choose another port.", the token file's C<IO> failure,
      or one of this class's own two (see L<#ERRORS>).

Both carry the port because a handler must be able to B<ignore a stale
answer>. A superseded start worker dispatches nothing at all -- but the
two failures that are decided before any worker exists (a module that
will not load, instructions that throw) are reported whatever has
happened since, and an application that dispatches these names itself
has no generation counter at all. Comparing C«$ev<port>» against the
port the state is waiting for is one line, and it is the difference
between a status bar that is right and one that is right most of the
time.

=head2 Why the endpoint is loaded late

L<Selkie::MCP::Endpoint> pulls in the whole Cro stack, which is the
heaviest thing a Selkie app is likely to load -- so it is reached by a
runtime C<require> that only happens once the user has actually turned
the server on. An app that never switches it on never pays for it, and
an app that wants to keep it that way can assert it: the module list of
a booted process must not contain it.

The C<require> runs on the thread that called C<apply>, before the
worker is spawned, and B<never on the worker>. An in-process C<require>
racing another thread's normal execution is a known MoarVM crash class
when the precompiled store is cold, and the thread it kills is the
process. Loading it here costs a deserialise, once, at the moment the
user asked for a server; loading it on the worker costs a crash report.

A defined C<&.endpoint-factory> replaces that load entirely, which is
what lets a test suite drive every path here without Cro ever being
loaded at all.

=head2 Testing without a socket

Two seams, and between them a test never binds anything:

=item C<&.endpoint-factory> is called as C«factory(%opts)» with the
      named arguments L<Selkie::MCP::Endpoint>C<.new> takes, and may
      answer with anything that has C<start>, C<stop>, C<running> and
      C<url>. A fake that blocks inside C<start> until the test releases
      a C<Promise> is how the supersession race above is tested
      deterministically rather than with a C<sleep> and a hope.
=item C<&.token-loader> is called as C«loader($.token-path)» and
      answers with the token as a C<Str>, so no test has to create a
      C<0600> file in somebody's home directory.

=head1 ATTRIBUTES

=item C<bridge> -- required L<Selkie::MCP::Bridge>. The one the tools
      are plugged into; every endpoint this class builds publishes it.
      Registering it on the store stays with the application, because
      that must happen at build time whether or not a server is ever
      started.
=item C<name> -- required C<Str>, the C<serverInfo> name. Make it
      identify the B<document>, not just the application.
=item C<version> -- C<serverInfo> version. Defaults to C<'0.1.0'>; pass
      the application's own.
=item C<token-path> -- required C<IO::Path>, where the bearer token is
      (or will be) written. Read on the B<worker>, so a file that has to
      be created does not cost the loop thread an C<open>.
=item C<instructions> -- optional C«--> Str» callable, evaluated on the
      calling thread at B<every> C<apply> that starts something. A
      callable rather than a C<Str> because the prose usually quotes
      live state, and state is read on the loop thread or not at all.
      Undefined means the endpoint gets no instructions.
=item C<endpoint-factory> -- optional C«-> %opts { ... }». See
      L<#Testing without a socket>.
=item C<token-loader> -- optional C«-> IO::Path { Str }». Defaults to
      L<Selkie::MCP::Token>'s C<load-or-create>.
=item C<host> -- the interface to bind. Loopback, and there is no good
      reason to change it.
=item C<path> -- the path the endpoint answers on. Normalised the same
      way L<Selkie::MCP::Endpoint> normalises it, so C<'/mcp/'> and
      C<'mcp'> are the same endpoint.
=item C<started-event> / C<failed-event> -- the event names a start's
      outcome is dispatched under. Defaulted to C<'mcp/started'> and
      C<'mcp/start-failed'>; name them for your own app if it already
      has an event vocabulary.
=item C<worker-budget> -- how many seconds C<shutdown> waits for a start
      that is still in flight. Five by default: C<Endpoint.start> is
      bounded by its own self-probe, so longer than that is not "the
      worker is busy", it is "the worker is wedged", and a quit that
      waits any longer is a quit the user reaches for the window's close
      button during.

=head1 METHODS

=item C<apply(Selkie::Store:D $store, Bool:D :$enabled!, Int:D :$port!
      --> Nil)> -- make the running server match, and return without
      waiting for it. See L<#One owner>.
=item C<status(--> Hash)> -- C«{ running => Bool, url => Str,
      port => Int }» as the B<process> sees it. C<url> is C<''> and
      C<port> is C<0> when nothing is running, so both are always
      defined and neither can be mistaken for a real answer.
=item C<shutdown(--> Nil)> -- stop what is listening, wait (bounded) for
      what is starting, and never throw. Safe from a C<LEAVE>, safe
      twice, safe when nothing ever ran. Not a latch: a later C<apply>
      starts again.

=head1 ERRORS

C<apply> B<dies> for exactly one thing, and it is a caller's bug rather
than a runtime failure: a port outside C«1..65535». Validate the user's
typing at the dialog, where the message can be shown beside the field
they typed it in; by the time an event has been dispatched, a port that
could never bind is a defect. Nothing is started or stopped by a call
that dies -- a running server keeps running.

B<Everything else comes back as C«$.failed-event»>, because C<apply> is
called from an effect and C<shutdown> from a C<LEAVE>, and neither is a
place an exception helps. The messages a user is likely to see:

=item C<"The MCP endpoint cannot listen on 127.0.0.1:7440: port 7440 is
      already in use (...). Choose another port."> -- from
      L<Selkie::MCP::Endpoint>. Another window, or another program.
=item C<"the MCP server code could not be loaded: ..."> -- the
      C<Selkie::MCP> distribution is not installed, or its endpoint
      module will not compile.
=item C<"the MCP server instructions could not be built: ..."> -- the
      C<&.instructions> callable threw. The server is not started; the
      state it was going to quote is what needs fixing.
=item Whatever the token file's C<IO> failure says, when the directory
      it lives in is not writable.

Two situations get a line on C<$*ERR> and nothing else, because they are
"this should not happen" rather than news for the user: a start worker
that throws where it cannot (its own C<CATCH> is a backstop), and a
superseded endpoint that will not stop -- which is the one leak this
class exists to prevent and therefore the one worth a log line.

=head1 SEE ALSO

=item L<Selkie::MCP::Endpoint> -- what C<apply> starts
=item L<Selkie::MCP::Bridge> -- how a tool call reaches the loop thread
=item L<Selkie::MCP::Token> -- the token this loads by default
=item L<Selkie::MCP> -- the umbrella, and the place to start reading

=end pod

use Selkie::Store;

use Selkie::MCP::Bridge;
use Selkie::MCP::Token;

unit class Selkie::MCP::Lifecycle;

#| The bridge whose tools every endpoint this class builds publishes.
#| Plugged and registered by the application before anything starts:
#| an endpoint reads the catalog once, at C<start>.
has Selkie::MCP::Bridge:D $.bridge is required;

#| The C<serverInfo> name a client sees. Identify the document, not just
#| the application -- C<myapp:household> rather than C<myapp> -- because
#| a user with two windows open configures two servers.
has Str:D $.name is required;

#| Reported as C<serverInfo.version>. The application's version.
has Str:D $.version = '0.1.0';

#| Where the bearer token is, or will be. Read on the worker by
#| C<&.token-loader> or by L<Selkie::MCP::Token>'s C<load-or-create>.
has IO::Path:D $.token-path is required;

#|( What the server tells a model before it calls anything, as a
    callable evaluated on the B<calling> thread at every start:

        instructions => { "Live, read-only access to { $doc.name }." }

    A callable and not a C<Str> because the prose almost always quotes
    live state, and live state is read on the loop thread or not at
    all. May be undefined, in which case the endpoint gets none. )
has &.instructions;

#|( How an endpoint is built, for a test that must not open a socket.
    Called as C«endpoint-factory(%opts)» with the named arguments
    L<Selkie::MCP::Endpoint>C<.new> takes, and expected to answer with
    anything that has C<start>, C<stop>, C<running> and C<url>.

    Undefined -- the shipping case -- means the real endpoint, loaded
    on the calling thread and constructed on the worker. A defined
    factory also means the C<require> never happens, which is what
    keeps Cro out of a test process. )
has &.endpoint-factory;

#| Where the bearer token comes from. Called as
#| C«token-loader($.token-path)» and expected to answer with the token
#| as a C<Str>. Undefined means C<load-or-create>, which creates a 0600
#| file on first use.
has &.token-loader;

#| The interface to bind. See L<Selkie::MCP>'s "Security" for why this
#| stays loopback.
has Str:D $.host = '127.0.0.1';

#| The path the endpoint answers on, normalised in C<TWEAK> exactly as
#| L<Selkie::MCP::Endpoint> normalises it.
has Str:D $.path = 'mcp';

#| The event a worker dispatches on success, with C«url» and C«port».
has Str:D $.started-event = 'mcp/started';

#| The event a worker dispatches on failure, with C«error» and C«port».
has Str:D $.failed-event = 'mcp/start-failed';

#| How many seconds C<shutdown> waits for a start still in flight. See
#| ATTRIBUTES for why five.
has Real:D $.worker-budget = 5;

#|( Everything below is guarded by this. The lock is held across
    C<Endpoint.stop> deliberately -- see "One owner" in the Pod. )
has Lock $!lock = Lock.new;

#| Bumped by every C<apply> that changes what is wanted, and by
#| C<shutdown>. A start worker carries the generation it was spawned
#| under and installs its endpoint only if that is still the current
#| one; anything else is a start that was superseded while it ran.
has Int $!generation = 0;

#| The endpoint that is listening, and the port it is listening on.
has $!endpoint;
has Int $!endpoint-port;

#| The port a B<current-generation> worker is starting on, or the type
#| object when none is. This is what makes a repeated C<apply> for the
#| port already being started a no-op rather than a second listener
#| racing the first onto the same socket.
has Int $!pending-port;

#| Start workers that have not finished yet. Kept so C<shutdown> can
#| wait for a late endpoint to be stopped rather than leaving the socket
#| to the operating system.
has @!workers;

#| The lazily loaded C<Selkie::MCP::Endpoint> class, and whether the
#| load has happened. Two fields rather than one, because the loaded
#| value is a B<type object>: memoising it with C«//=» would re-load on
#| every call, which is the difference between one C<require> and one
#| per settings save.
has $!endpoint-class;
has Bool $!endpoint-class-loaded = False;

submethod TWEAK(--> Nil) {
	die "Selkie::MCP::Lifecycle name must not be empty: it is how a "
	  ~ "client tells this server apart from every other one it is "
	  ~ "configured with."
		unless $!name.trim.chars;

	die "Selkie::MCP::Lifecycle version must not be empty."
		unless $!version.trim.chars;

	die "Selkie::MCP::Lifecycle host must not be empty."
		unless $!host.trim.chars;

	# Normalised here rather than left to the endpoint, so that the
	# option hash a factory sees and the URL a client is given agree
	# with each other whatever spelling the application used.
	$!path = $!path.split('/').grep(*.chars > 0).join('/');
	die "Selkie::MCP::Lifecycle path must name at least one path "
	  ~ "segment; got something that normalises to nothing."
		unless $!path.chars;

	# An empty event name would reach the store as a dispatch nothing
	# can ever have a handler for: a start whose outcome is unreportable
	# by construction.
	for (started-event => $!started-event,
		 failed-event  => $!failed-event) -> $pair {
		die "Selkie::MCP::Lifecycle {$pair.key} must not be empty: it "
		  ~ "is the event name a start's outcome is dispatched under."
			unless $pair.value.trim.chars;
	}

	die "Selkie::MCP::Lifecycle worker-budget must be greater than "
	  ~ "zero, got {$!worker-budget}. A budget of zero would abandon a "
	  ~ "worker that is mid-bind, which is the one thing shutdown "
	  ~ "exists to wait for."
		unless $!worker-budget > 0;
}

#|( Make the running server match C<:$enabled> and C<:$port>, and
    B<return without waiting for it>.

        $mcp.apply($store, enabled => True,  port => 7440);
        $mcp.apply($store, enabled => True,  port => 7441);   # moves it
        $mcp.apply($store, enabled => False, port => 7441);   # stops it

    Call it from the thread that owns the store -- an effect is the
    natural home. Everything that can be decided synchronously is:
    stopping a server that is running on the wrong port, or at all,
    happens before this returns, which is what makes "turn it off" and
    "move it" true the moment the user saves. Starting is the part that
    cannot be, so it runs on a worker and reports back by dispatching
    C<$.started-event> or C<$.failed-event> into C<$store>.

    A call that asks for what is already true -- the same port, already
    listening or already starting -- does nothing at all. Re-saving a
    settings dialog must not restart a healthy server. )
method apply(Selkie::Store:D $store, Bool:D :$enabled!, Int:D :$port!
			 --> Nil) {
	# Before the lock, and before anything is stopped: a port that could
	# never bind must not be able to take a working server down with it.
	die "Selkie::MCP::Lifecycle.apply was given port $port, which is "
	  ~ "not a port: it must be between 1 and 65535. Validate what the "
	  ~ "user typed where it was typed, not here."
		unless 1 <= $port <= 65535;

	my Int $gen = $!lock.protect: { self!reconcile($enabled, $port) };
	return without $gen;

	# Both of these run HERE, on the calling thread, and never on the
	# worker. The `require` because an in-process load racing another
	# thread's normal execution is a known MoarVM crash class; the
	# instructions because they read application state, which belongs to
	# this thread. Either can fail, and a failure is news the same way a
	# refused bind is news.
	my $class = Nil;
	my Str $failure;

	unless &!endpoint-factory.defined {
		CATCH {
			default {
				$failure = "the MCP server code could not be loaded: "
						 ~ .message;
			}
		}
		$class = self!endpoint-class;
	}

	my Str $instructions;
	if !$failure.defined && &!instructions.defined {
		CATCH {
			default {
				$failure = "the MCP server instructions could not be "
						 ~ "built: " ~ .message;
			}
		}
		my $answer = &!instructions();
		$instructions = $answer.defined ?? $answer.Str !! Str;
	}

	if $failure.defined {
		# The reconcile above recorded a start that is now never going
		# to happen. Left set, `pending-port` would make every later
		# attempt on this port a no-op -- a server that could not be
		# revived without restarting the app.
		$!lock.protect: {
			$!pending-port = Int if $!generation == $gen;
		};
		$store.dispatch($!failed-event, error => $failure, :$port);
		return;
	}

	$!lock.protect: {
		if $!generation == $gen {
			# `.List` before the assignment, not a bare Seq: assigning a
			# lazy grep over an array back into that same array is a
			# self-referential iteration, and the reification is free
			# here (the list is at most a couple of Promises long).
			my @live = @!workers.grep({ .status === Planned }).List;
			@!workers = @live;
			@!workers.push(start {
				# `start` already turns a throw into a broken Promise, so
				# this cannot take the process down -- but a broken
				# Promise nobody looks at is a failure nobody hears
				# about, and `shutdown` awaits these.
				CATCH {
					default {
						note "Selkie::MCP::Lifecycle[{$!name}]: the start "
						   ~ "worker for port $port failed unexpectedly: "
						   ~ .message;
					}
				}
				self!run-start($store, $gen, $port, $instructions, $class);
			});
		}
	};
	Nil
}

#|( Whether a server is listening, and where.

        $mcp.status;    # { running => True, port => 7440,
                        #   url => 'http://127.0.0.1:7440/mcp' }

    The B<process's> answer, not the store's: an app's own mirror is
    written by handlers and can legitimately say "starting" while this
    still says nothing is running. For diagnostics and tests.

    C<url> is C<''> and C<port> is C<0> when nothing is running. Both
    are always defined, and neither is a value an endpoint could ever
    have. )
method status(--> Hash) {
	$!lock.protect: {
		my $ep = $!endpoint;
		%(
			running => $ep.defined,
			url     => ($ep.defined ?? $ep.url.Str !! ''),
			port    => ($ep.defined ?? ($!endpoint-port // 0) !! 0),
		);
	};
}

#|( Stop whatever is listening and wait for whatever is starting.

        LEAVE { $mcp.shutdown }

    Safe from a C<LEAVE>, safe to call twice, safe to call when nothing
    ever ran, and B<never throws>: it is on the quit path, where the
    only thing worse than a socket left open is an exception raised
    while closing it.

    Bounded at both ends. The endpoint's own stop is bounded by
    L<Selkie::MCP::Endpoint>, and a start worker still in flight is
    waited on for C<$.worker-budget> seconds -- after which the process
    is on its way out anyway and the operating system reclaims the
    port. )
method shutdown(--> Nil) {
	my $endpoint;
	my @live;
	$!lock.protect: {
		$!generation++;
		$!pending-port  = Int;
		$endpoint       = $!endpoint;
		$!endpoint      = Nil;
		$!endpoint-port = Int;
		# Copied and cleared inside the lock: the await below must not
		# hold it, because a worker landing at that moment needs it to
		# stop its own endpoint.
		@live     = @!workers.grep({ .status === Planned });
		@!workers = ();
	};

	try $endpoint.stop if $endpoint.defined;
	if @live {
		try await Promise.anyof(Promise.allof(@live),
								Promise.in($!worker-budget));
	}
	Nil
}

# --- The locked half ------------------------------------------------------

#|( Decide what has to happen for C<$enabled>/C<$port> to be true, do
    the synchronous part of it, and answer with the generation a start
    worker should be spawned under -- or the C<Int> type object when no
    worker is wanted.

    Called with the lock held. )
method !reconcile(Bool:D $enabled, Int:D $port --> Int) {
	if $enabled {
		# Already listening on exactly this port, or already starting on
		# it. Re-saving the settings dialog without changing anything
		# must not restart a healthy server.
		return Int if $!endpoint.defined
				   && ($!endpoint-port // 0) == $port;
		return Int if $!pending-port.defined && $!pending-port == $port;
	} else {
		return Int if !$!endpoint.defined && !$!pending-port.defined;
	}

	# Everything in flight is now superseded, and anything listening is
	# listening on the wrong thing.
	$!generation++;
	$!pending-port = Int;
	self!stop-current;

	return Int unless $enabled;

	$!pending-port = $port;
	$!generation;
}

#| Stop and forget the current endpoint, if there is one. Lock held.
#| Never throws: a stop that fails leaves nothing behind here either
#| way, and the caller is on its way to starting something else.
method !stop-current(--> Nil) {
	my $ep = $!endpoint;
	$!endpoint      = Nil;
	$!endpoint-port = Int;
	return without $ep;
	try $ep.stop;
	Nil
}

# --- The worker half ------------------------------------------------------

#|( One start attempt, on a worker thread.

    Three outcomes, and all three end in the same shape: the store is
    told, or it deliberately is not.

    =item B<It started and is still wanted> -- installed as the current
       endpoint, and C<$.started-event> is dispatched.
    =item B<It started and is not wanted any more> -- stopped again, and
       nothing is dispatched. A user who switched the server off while
       it was starting gets what they asked for, not a server that
       appears a second later.
    =item B<It did not start> -- C<$.failed-event> is dispatched with
       the endpoint's own message, which names the port and says what to
       do about it. Unless it was superseded, in which case a failure to
       start something nobody wants any more is not news.

    Nothing is dispatched while the lock is held: the loop thread takes
    this lock from inside an effect, and dispatching under it would put
    the store's queue and this lock in two different orders on two
    threads. )
method !run-start(Selkie::Store:D $store, Int:D $gen, Int:D $port,
				  Str $instructions, $class --> Nil) {
	my $endpoint;
	my Str $error;
	{
		CATCH { default { $error = .message } }
		my %opts = (
			bridge       => $!bridge,
			name         => $!name,
			version      => $!version,
			instructions => $instructions,
			token        => self!token,
			host         => $!host,
			port         => $port,
			path         => $!path,
		);
		$endpoint = &!endpoint-factory.defined
			?? &!endpoint-factory(%opts)
			!! $class.new(|%opts);
		$endpoint.start;
	}

	if $error.defined {
		# A start that threw part-way can still have bound something --
		# `Endpoint.start` cleans up after itself, but a factory in a
		# test need not, and a listener nobody is holding a reference to
		# is exactly what this class exists to prevent.
		try $endpoint.stop if $endpoint.defined && $endpoint.running;

		my Bool $current = $!lock.protect: {
			my Bool $ok = $!generation == $gen;
			$!pending-port = Int if $ok;
			$ok;
		};
		$store.dispatch($!failed-event, :$error, :$port) if $current;
		return;
	}

	my Bool $current = $!lock.protect: {
		my Bool $ok = $!generation == $gen;
		if $ok {
			$!endpoint      = $endpoint;
			$!endpoint-port = $port;
			$!pending-port  = Int;
		}
		$ok;
	};

	if $current {
		$store.dispatch($!started-event, url => $endpoint.url.Str, :$port);
	} else {
		# The one case worth a line on stderr (which an app points at
		# its error log): a superseded endpoint that will not stop is a
		# port still held by a process that believes it released it.
		my $stopped = try { $endpoint.stop; True };
		note "Selkie::MCP::Lifecycle[{$!name}]: a superseded server on "
		   ~ "port $port could not be stopped: "
		   ~ (($! andthen .message) // 'no reason given')
			unless $stopped;
	}
	Nil
}

#| The bearer token, from the injected loader or from the real one.
method !token(--> Str) {
	&!token-loader.defined
		?? (&!token-loader($!token-path) // '').Str
		!! load-or-create($!token-path);
}

#|( The C<Selkie::MCP::Endpoint> class, loaded on first use.

    The return value of C<require> is B<captured> rather than looked up
    again with C«::('...')»: this compunit C<use>s two of this
    distribution's other modules, and a C<use> of one sibling installs a
    package stub that a later runtime lookup of another resolves
    against -- and never finds. )
method !endpoint-class() {
	unless $!endpoint-class-loaded {
		$!endpoint-class = (require ::('Selkie::MCP::Endpoint'));
		$!endpoint-class-loaded = True;
	}
	$!endpoint-class;
}
