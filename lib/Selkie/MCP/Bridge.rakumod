=begin pod

=head1 NAME

Selkie::MCP::Bridge - answer an MCP call from the Selkie loop thread, without blocking it

=head1 SYNOPSIS

=begin code :lang<raku>

use Selkie::Store;
use Selkie::MCP::Bridge;
use Selkie::MCP::Test::Kit;

my $store  = Selkie::Store.new;
my $bridge = Selkie::MCP::Bridge.new;

# Once, on the loop thread, while the app is being built.
$bridge.register($store);
$bridge.plug(Selkie::MCP::Test::Kit.new);      # prefix 'kit' by default

say $bridge.tools.map(*<name>).sort.join(', ');
# kit_boom, kit_count, kit_echo, kit_slow

# From anywhere else -- a Cro request thread, a test's worker -- ask a
# question and block until the loop thread has answered it.
my $answer = start { $bridge.ask('kit_echo', %( text => 'hello' )) };

# ...meanwhile the app's own loop keeps ticking, and one of those ticks
# runs the query:
$store.tick until $answer.status !~~ Planned;

say $answer.result<structuredContent>;         # {text => hello}
say $answer.result<content>[0]<text>;          # {"text":"hello"}

=end code

=head1 DESCRIPTION

An MCP request arrives on a Cro thread. The answer lives on the Selkie
loop thread — in a workspace, a derived view, a database handle pinned
to that thread — and L<Selkie::Store>'s C<dispatch> is the B<only>
method that may be called across threads at all.

This class is the rendezvous between those two facts, and it is the
whole of the store-side story: it has no idea that HTTP exists, does not
load Cro, and can be driven from a test with nothing but a
C<Selkie::Store> and a C<tick>.

    Cro thread                          loop thread
    ──────────                          ───────────
    ask('kit_echo', %args)
      park { id, tool, args, query, vow }
      store.dispatch('selkie-mcp/call', :id, :tool)
      await vow, or $.timeout   ──────► tick: selkie-mcp/call handler
                                          → effect selkie-mcp/run { id }
                                        selkie-mcp/run: take(id), run query
                                          → vow.keep(data) / vow.break(x)
      ◄── encoded as an MCP tool result ──

=head2 Two registrations, and why they are separate

C<register> installs an B<event handler> and an B<effect>:

=item C<selkie-mcp/call> (C<reg-event-fx>) is pure. It reads
C«{ id, tool }» off the event and returns exactly one effect. It writes
no state and touches nothing else.

=item C<selkie-mcp/run> (C<reg-fx>) does the work: it takes the parked
entry out of the table by id and runs the query.

The split is not ceremony. Selkie records every event and can replay a
session, and "events carry data, never objects" is the rule that makes
that possible — so the arguments never travel in the event (they are
user data, and recording them would put a user's questions in a log),
and neither does the C<Promise>. The event carries an C<id>; the
C<Promise>, the arguments and the query live in a lock-protected table
this object owns, which a replay cannot reach.

That is also why C<selkie-mcp/run> is a B<no-op when nothing is parked
under the id>. An off-thread dispatch is recorded as a replay root and
re-injected on replay, so a replayed session I<will> run this effect for
a call that finished days ago. So will a call that timed out, and so
will one that arrived as the endpoint was stopping. All three are the
same case, and the answer to all three is silence.

=head2 Back-pressure and time

Two limits, both of them about protecting the loop thread:

=item C<$.max-in-flight> (4) caps how many calls may be parked at once.
The fifth is refused immediately with an C<isError> result rather than
queued: the queries all run on one thread, so a deep queue only converts
a fast refusal into a slow timeout.

=item C<$.timeout> (10 seconds) is how long C<ask> waits. A query that
has not answered by then gets its entry taken back — so the slot is
freed even if the loop thread is wedged — and the caller is told, in a
message naming the number of seconds.

The first call after the app has been idle for a while can wait up to
about 250 ms before the loop even sees the dispatch: Selkie's idle
ladder floors at 4 Hz and nothing wakes it on dispatch. Store activity
then lifts the loop back to 30 Hz, so a follow-up call is answered in
tens of milliseconds. This is worth knowing and not worth fixing with a
heartbeat, which would cost battery all day to save 250 ms occasionally.

=head2 Suspending

C<suspend> is what an endpoint calls when it is going away. It breaks
every parked vow — so no Cro thread is left blocked on a UI that has
stopped ticking — and refuses everything asked afterwards, until
C<resume>. Both are idempotent.

C<Selkie::MCP::Endpoint.stop> calls C<suspend>, and C<start> calls
C<resume>, so an app that only ever goes through the endpoint never
needs to touch either.

=head2 Result encoding

Whatever a query returns is encoded into an MCP tool result:

=item A C<Hash> becomes C«{ content => [ text ], structuredContent => the hash }»,
where the text is the hash as JSON with sorted keys. This is the shape
to prefer: a client that understands C<structuredContent> gets typed
data, and one that does not still gets readable JSON.
=item A C<List> becomes JSON text, with no C<structuredContent> —
C<structuredContent> is defined as an object.
=item A C<Str> becomes itself, verbatim.
=item A C<Numeric> becomes its C<.Str>; a C<Bool> becomes JSON C<true> or C<false>. Hash and List text is compact JSON (no pretty-printing), since C<structuredContent> already carries the structure.

An exception thrown by a query becomes C«{ content => [ its message ],
isError => True }», which is exactly how a query should say "no such
category": C«die "no category $id"» reaches the model as a sentence it
can act on.

=head1 ERRORS

The bridge is careful about I<where> a failure surfaces. Anything that
is the calling client's problem comes back as an C<isError> B<result>,
because a tool call that cannot be answered is still a tool call that
was answered:

=item the bridge is suspended (the reason is the message);
=item C<$.max-in-flight> calls are already parked;
=item no tool by that name is plugged;
=item C<register> was never called, so there is no store to dispatch to;
=item the query threw (its message);
=item the query returned something that is not plain data (its type is
named);
=item nothing answered within C<$.timeout> seconds.

Anything that is the B<embedding application's> problem throws instead,
at the call that got it wrong:

=item C<register> on a second, different store;
=item C<plug> of a toolkit whose prefixed names collide with one already
plugged;
=item anything L<Selkie::MCP::Registrar> refuses;
=item a C<dispatch> that itself throws — the entry is unparked first, so
a store that refuses events does not strand a thread.

=head1 SEE ALSO

=item L<Selkie::MCP::Toolkit> — what C<plug> takes
=item L<Selkie::MCP::Endpoint> — the HTTP half, which calls C<ask>
=item L<Selkie::MCP::Test::Kit> — four tools to drive this with
=item L<Selkie::Store> — C<dispatch>, C<reg-event-fx>, C<reg-fx>

=end pod

use JSON::Fast;

use Selkie::Store;
use Selkie::MCP::Registrar;
use Selkie::MCP::Toolkit;

unit class Selkie::MCP::Bridge;

#| The event an C<ask> dispatches. Carries C«{ id, tool }» and nothing
#| else -- see L<#Two registrations, and why they are separate>.
our constant CALL-EVENT = 'selkie-mcp/call';

#| The effect that does the work, keyed by the same id.
our constant RUN-EFFECT = 'selkie-mcp/run';

#| What C<suspend> says when the caller does not say anything.
our constant DEFAULT-SUSPEND-REASON = 'the MCP bridge is suspended';

#| Seconds C<ask> waits for the loop thread before giving up. Ten:
#| long enough for a recompute on a large document, short enough that a
#| wedged UI does not look like a hung client.
has Real:D $.timeout = 10;

#| How many calls may be parked at once. Four, matching the number of
#| read-only calls MCP::Client will batch, so a client doing the maximum
#| it is licensed to do is not refused for it.
has Int:D $.max-in-flight = 4;

# Everything below is touched from at least two threads and lives behind
# this one lock. It is held only for table operations -- never across a
# query, a dispatch or an await.
has Lock $!lock = Lock.new;

# id => { id, tool, args, query, vow }
has %!pending;

# The id counter. Ids are only ever compared for equality, so a plain
# ascending integer behind a prefix is enough.
has Int $!next = 0;

has Bool $!suspended = False;
has Str  $!suspend-reason = '';

# Tool entries from every plugged toolkit, in plug order, with names
# already prefixed.
has @!entries;

# Prefixed name => entry, for the lookup ask() does per call.
has %!by-name;

# The store register() was given, and the one every ask() dispatches
# into.
has Selkie::Store $!store;

submethod TWEAK(--> Nil) {
	die "Selkie::MCP::Bridge timeout must be a positive number of "
	  ~ "seconds, got {$!timeout}. A zero or negative budget would "
	  ~ "refuse every call before the loop thread had seen it."
		unless $!timeout > 0;
	die "Selkie::MCP::Bridge max-in-flight must be at least 1, got "
	  ~ "{$!max-in-flight}. Zero would refuse every call."
		unless $!max-in-flight >= 1;
}

#|( Install the two store registrations. B<Call this on the loop
    thread>, once, while the app is being built:

        my $bridge = Selkie::MCP::Bridge.new;
        $bridge.register($store);

    Idempotent for the store it was first given -- calling it again is a
    no-op, so a screen that rebuilds does not have to remember whether
    it has already done this. Registering a B<different> store is an
    error: a bridge's parked calls all dispatch into one store, and
    swapping it would strand them.

    Registration is the only thing that must happen on the loop thread.
    C<ask>, C<suspend>, C<resume>, C<tools> and C<pending-count> are all
    safe from anywhere. )
method register(Selkie::Store:D $store --> Nil) {
	if $!store.defined {
		die "This Selkie::MCP::Bridge is already registered on a different "
		  ~ "Selkie::Store. A bridge belongs to one store: build a second "
		  ~ "bridge for a second store."
			unless $!store === $store;
		return;
	}
	$!store = $store;

	# Pure: reads the id off the event, returns one effect, writes no
	# state. Everything that is not plain data -- the Promise, the
	# arguments, the query -- stays in %!pending, keyed by that id.
	$store.reg-event-fx(CALL-EVENT, -> %cofx, $ev {
		# (RUN-EFFECT) parenthesised: a bareword left of `=>` is
		# autoquoted, so `RUN-EFFECT => …` would name an effect
		# literally called 'RUN-EFFECT'. The trailing comma makes this a
		# one-element List of Pairs -- the canonical ordered effect form.
		((RUN-EFFECT) => { id => $ev<id> },);
	});

	# :replace because an app may re-register over a bridge that is
	# being swapped out mid-session, and the duplicate-registration
	# warning would be noise rather than news.
	$store.reg-fx(RUN-EFFECT, -> $fx-store, %params {
		self!run(%params<id>);
	}, :replace);
}

#|( Add a toolkit's tools to this bridge, under a prefix.

        $bridge.plug($kit);                      # $kit.default-prefix
        $bridge.plug($kit, prefix => 'other');   # override it
        $bridge.plug($kit, prefix => '');        # no prefix at all

    C<:prefix> beats C<default-prefix> when it is B<defined>; an empty
    string is defined, and means "no prefix". Returns the bridge, so
    plugs chain:

        $bridge.plug($budget-kit).plug($debug-kit, prefix => 'debug');

    May be called at any time before L<Selkie::MCP::Endpoint>C<.start>
    reads C<tools> -- the endpoint builds its catalog once, at start, so
    a toolkit plugged after that is not on the wire until the next
    C<start>.

    Dies when a prefixed name collides with one already plugged. Two
    toolkits with a C<summary> each is the ordinary case and the reason
    prefixes exist; two that resolve to the same full name is a
    configuration mistake, and a silent winner would be a tool that
    quietly stopped being reachable. )
method plug(Selkie::MCP::Toolkit:D $kit, Str :$prefix --> ::?CLASS:D) {
	my $chosen = $prefix // $kit.default-prefix;
	my $registrar = Selkie::MCP::Registrar.new(prefix => $chosen);
	$kit.register($registrar);

	my @new = $registrar.entries;
	$!lock.protect: {
		for @new -> %entry {
			die "Duplicate MCP tool '{%entry<name>}': {$kit.^name} registers "
			  ~ "a name another plugged toolkit already uses. Plug one of "
			  ~ "them under a different prefix."
				if %!by-name{%entry<name>}:exists;
			%!by-name{%entry<name>} = %entry;
			@!entries.push: %entry;
		}
	};

	self;
}

#|( Every plugged tool, in plug order, as the immutable entry snapshots
    L<Selkie::MCP::Registrar> makes:

        for $bridge.tools -> %tool {
            say "{%tool<name>}: {%tool<description>}";
        }

    Names are already prefixed. This is what an endpoint builds its
    catalog from. )
method tools(--> List) {
	$!lock.protect: { @!entries.List };
}

#|( Call a tool and block until the loop thread answers, or until
    C<$.timeout> seconds have passed. Safe from any thread B<except> the
    loop thread itself -- calling it from there would park a call that
    only that same thread could ever answer.

        my %result = $bridge.ask('kit_echo', %( text => 'hi' ));
        say %result<content>[0]<text>;

    B<Always returns a Hash>, and never throws for anything the caller
    could have done differently. See L<#Result encoding> for the shape
    of a success and L<#ERRORS> for the seven ways it comes back with
    C«isError => True». )
method ask(Str:D $tool, %args --> Hash) {
	my $promise = Promise.new;
	my $vow     = $promise.vow;
	my %copy    = plain-copy(%args);

	my Str $refusal;
	my Str $id;
	my $store;

	# One acquisition for the checks AND the park: a suspend landing
	# between a separate check and a separate park would drain the table
	# first and leave this vow parked with nobody to break it.
	$!lock.protect: {
		if $!suspended {
			$refusal = $!suspend-reason || DEFAULT-SUSPEND-REASON;
		}
		elsif !$!store.defined {
			$refusal = "the MCP bridge is not connected to a Selkie store yet";
		}
		elsif %!pending.elems >= $!max-in-flight {
			$refusal = "too many MCP calls in flight ({$!max-in-flight})";
		}
		elsif !(%!by-name{$tool}:exists) {
			$refusal = "no such tool '$tool'";
		}
		else {
			$id = 'mcp-' ~ ++$!next;
			%!pending{$id} = %(
				:$id, :$tool,
				args  => %copy,
				query => %!by-name{$tool}<query>,
				:$vow,
			);
			$store = $!store;
		}
	};

	return error-result($refusal) if $refusal.defined;

	{
		# A store that refuses the dispatch would otherwise leave this
		# entry parked forever, holding one of the in-flight slots, so
		# take it back before the exception leaves.
		CATCH { default { self!take($id); .rethrow } }
		$store.dispatch(CALL-EVENT, :$id, :$tool);
	}

	# anyof completes on the first of the two, whether the vow was kept
	# or broken, so this await never throws.
	await Promise.anyof($promise, Promise.in($!timeout));

	if $promise.status === Planned {
		# Free the slot whether or not we win the race with a query that
		# is finishing right now: if the effect already took the entry
		# it will settle a vow nobody is listening to, which is
		# harmless, and the slot is free either way.
		self!take($id);
		return error-result("the app did not answer within {$!timeout}s");
	}

	return error-result($promise.cause.message) if $promise.status === Broken;

	encode-result($promise.result, $tool);
}

#|( Break every parked call and refuse new ones until C<resume>.

        $bridge.suspend('the MCP endpoint is stopping');

    Idempotent, and safe from any thread. Every parked caller wakes with
    an C<isError> result carrying C<$reason>, which is the point: a Cro
    thread blocked on an app that has stopped ticking would otherwise
    wait out the full timeout for an answer that is never coming. )
method suspend(Str:D $reason = DEFAULT-SUSPEND-REASON --> Nil) {
	my @stranded = $!lock.protect: {
		$!suspended      = True;
		$!suspend-reason = $reason;
		# Values first, then empty the table: .values of a hash being
		# emptied underneath the iteration is a list over a structure
		# that is changing.
		my @all = %!pending.values.List;
		%!pending = %();
		@all;
	};

	# Outside the lock: a vow's `break` wakes another thread, and waking
	# a thread while holding the lock it is about to want is how a
	# deadlock starts.
	.<vow>.break($reason) for @stranded;
}

#| Lift a C<suspend>. Idempotent; a bridge that was never suspended is
#| unchanged.
method resume(--> Nil) {
	$!lock.protect: {
		$!suspended      = False;
		$!suspend-reason = '';
	};
}

#| True while C<suspend> is in force.
method suspended(--> Bool:D) {
	$!lock.protect: { $!suspended };
}

#| How many calls are parked right now. A snapshot: it can change
#| before the caller reads it, and it is meant for diagnostics and
#| tests, not for a caller's own back-pressure decision (C<ask> makes
#| that one, atomically).
method pending-count(--> Int:D) {
	$!lock.protect: { %!pending.elems };
}

method gist(--> Str:D) {
	"Selkie::MCP::Bridge<{@!entries.elems} tools, "
	  ~ "{self.pending-count} pending{self.suspended ?? ', suspended' !! ''}>";
}

# --- The loop-thread half ---

#|( The C<selkie-mcp/run> effect body. Runs on the loop thread, inside
    the tick that processed the C<selkie-mcp/call> event.

    B<Never throws.> An effect executor that throws takes the rest of
    the tick's effect map with it, and the one thread that could report
    the problem is the one that would be killed by it. )
method !run($id --> Nil) {
	my %entry = self!take($id);

	# Nothing parked under this id, which is normal in three cases and a
	# bug in none of them: a replayed session re-injecting a call that
	# finished long ago, a call whose caller timed out and took its
	# entry back, and a call that was suspended out from under the
	# effect. All three mean "there is nobody to answer".
	return unless %entry.elems;

	my &query = %entry<query>;
	my $outcome;
	my $failure;
	{
		# CATCH first, value last: a CATCH block written as the last
		# statement sinks the block's value.
		CATCH { default { $failure = $_ } }
		$outcome = query(%entry<args>);
	}

	# keep/break only throw on an already-settled promise, which !take
	# makes impossible -- but "never throws" has to hold even when that
	# reasoning is wrong one day.
	try {
		$failure.defined
			?? %entry<vow>.break($failure)
			!! %entry<vow>.keep($outcome);
	}
}

#|( Remove one parked entry and hand it back, or an empty C<Hash> when
    there is not one. The single place the table shrinks, which is what
    makes "the effect ran it" and "the caller timed out" mutually
    exclusive rather than merely unlikely. )
method !take($id --> Hash) {
	return %() unless $id ~~ Str:D;
	$!lock.protect: {
		# Copied INSIDE the lock: handing back %!pending{$id} itself
		# would be a window onto the table.
		my %entry = %!pending{$id}:exists ?? %!pending{$id} !! %();
		%!pending{$id}:delete;
		%entry;
	};
}

# --- Encoding ---

# The tool-result shapes, in one place. The trailing commas in the
# `content` arrays are load-bearing: `[ %h ]` applies the single-arg
# rule and flattens the Hash into its Pairs, so an array of one content
# object becomes an array of its keys and values.

my sub error-result(Str:D $message --> Hash) {
	%(
		content => [ %( type => 'text', text => $message ), ],
		isError => True,
	);
}

my sub text-result(Str:D $text --> Hash) {
	%( content => [ %( type => 'text', text => $text ), ] );
}

#|( Encode whatever a query returned. C<$tool> is only ever used to name
    the offender in the "that is not plain data" message -- a tool that
    hands back a live object is a bug in the toolkit, and the report has
    to say which toolkit. )
my sub encode-result($data, Str:D $tool --> Hash) {
	# Bool before Numeric, deliberately: Bool is an Int enum, so a
	# Numeric test catches True and reports it as a number.
	return %(
		|text-result(to-json($data.Hash, :sorted-keys, :!pretty)),
		structuredContent => $data.Hash,
	) if $data ~~ Associative;

	return text-result(to-json($data.List, :!pretty)) if $data ~~ Positional && $data !~~ Blob;
	return text-result($data)               if $data ~~ Str;
	return text-result(to-json($data))     if $data ~~ Bool;
	return text-result($data.Str)           if $data ~~ Numeric;

	error-result(
		"the tool '$tool' returned a {$data.^name} where plain data was "
	  ~ "expected. A query returns a Hash, a List, a Str, a Numeric or a "
	  ~ "Bool -- see Selkie::MCP::Registrar's query contract."
	);
}

#|( A deep copy of plain data. The arguments a client sent are copied on
    the way in so the parked entry is not a window onto whatever the
    transport is reusing, and so a query cannot reach back through them.

    Undefined first, and not as a nicety: a type object smart-matches
    the role it would have done -- C«Hash ~~ Associative» is True -- so
    the Associative branch would call C<.map> on a Hash TYPE OBJECT,
    which iterates as a one-item list of itself and dies reaching for
    C<.key>. A type object is immutable, so handing it back as it is
    B<is> the copy. )
my sub plain-copy($value) {
	return $value unless $value.defined;
	return $value.Hash.map({ .key => plain-copy(.value) }).Hash
		if $value ~~ Associative;
	return $value.list.map({ plain-copy($_) }).List
		if $value ~~ Positional && $value !~~ Blob;
	$value;
}
