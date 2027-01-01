=begin pod

=head1 NAME

Selkie::MCP::Test::Kit - four tools that exercise every path through the bridge

=head1 SYNOPSIS

=begin code :lang<raku>

use Test;
use Selkie::Store;
use Selkie::MCP::Bridge;
use Selkie::MCP::Test::Kit;

my $store  = Selkie::Store.new;
my $bridge = Selkie::MCP::Bridge.new(timeout => 1);
$bridge.register($store);
$bridge.plug(Selkie::MCP::Test::Kit.new);

# A worker asks; the test's own thread is the "loop thread".
my $call = start { $bridge.ask('kit_echo', %( text => 'hi' )) };
$store.tick until $call.status !~~ Planned;

is $call.result<structuredContent>, { text => 'hi' }, 'the echo came back';

done-testing;

=end code

=head1 DESCRIPTION

A L<Selkie::MCP::Toolkit> that ships in C<lib/> rather than in C<t/>,
deliberately: it is how a consuming application proves I<its> wiring —
that its store ticks, that its endpoint authenticates, that its client
can reach it — without first having to write a toolkit of its own, and
without a real one's answers muddying the picture.

Four tools, and between them they reach every branch the bridge has:

=item C<echo> — takes C<text>, returns C«{ text => … }». A Hash, so
C<structuredContent> is exercised.
=item C<boom> — takes nothing, dies. The C<isError> path.
=item C<slow> — takes C<seconds>, sleeps on the loop thread. The timeout
path.
=item C<count> — takes nothing, returns C«{ n => … }», counting up.
Proves sequencing.

The default prefix is C<kit>, so the wire names are C<kit_echo>,
C<kit_boom>, C<kit_slow> and C<kit_count>.

=head2 What each one is for

C<echo> is the happy path and the C<structuredContent> path at once. It
returns a Hash, which is the shape L<Selkie::MCP::Bridge> encodes into
both C<content> (as sorted-key JSON) and C<structuredContent> (as typed
data), so one call proves both halves of the encoder.

C<boom> dies with the message C<boom>. A query that throws is not a
crash: the bridge turns it into C«{ isError => True }» with the
exception's message, which is the mechanism a real toolkit uses to say
"no such category". Asserting on C<boom> is asserting that mechanism.

C<slow> sleeps B<on the loop thread>, on purpose, which is the one thing
L<Selkie::MCP::Registrar>'s query contract tells real toolkits never to
do. It is here so a test can drive the timeout without a real slow
query: C«ask('kit_slow', %( seconds => 0.5 ))» against a bridge built
with C«timeout => 0.3» comes back as an C<isError> naming the budget,
and the sleep finishes later with nobody listening.

C<count> returns C«{ n => 1 }», then C«{ n => 2 }», and so on, per
instance. Two calls that come back with C<1> and C<2> prove the queries
ran one after another on one thread; two that both say C<1> would mean
the effect ran twice against a stale entry.

=head2 Instances are independent

The counter belongs to the instance, not to the class, so two kits
plugged into two bridges count separately and a test does not have to
reset anything between files:

=begin code :lang<raku>
my $a = Selkie::MCP::Test::Kit.new;
my $b = Selkie::MCP::Test::Kit.new;
# $a's count and $b's count start at 1 each.
=end code

=head1 ERRORS

C<boom> always dies, which is its job. C<slow> dies when C<seconds> is
not a non-negative number, naming what it was given. Everything else
here answers.

=head1 SEE ALSO

=item L<Selkie::MCP::Toolkit> — the role this composes, and how to write your own
=item L<Selkie::MCP::Bridge> — what these tools are plugged into
=item L<Selkie::MCP> — the umbrella, and the place to start reading

=end pod

use Selkie::MCP::Registrar;
use Selkie::MCP::Toolkit;

unit class Selkie::MCP::Test::Kit does Selkie::MCP::Toolkit;

# Per instance, and read/written only on the loop thread -- which is
# exactly the point of `count`: if two calls ever saw the same value,
# the bridge's one-query-at-a-time contract would be broken.
has Int $!counter = 0;

method default-prefix(--> Str) { 'kit' }

method register(Selkie::MCP::Registrar:D $registrar) {
	$registrar.tool: 'echo',
		description => 'Return the text argument in a one-key object.',
		params      => {
			text => {
				type        => 'string',
				description => 'Text to echo back',
				required    => True,
			},
		},
		query       => -> %args { %( text => %args<text> ) };

	$registrar.tool: 'boom',
		description => 'Always fails, with the message "boom".',
		query       => -> %args { die 'boom' };

	$registrar.tool: 'slow',
		description => 'Sleep on the loop thread for a while, then report how long.',
		params      => {
			seconds => {
				type        => 'number',
				description => 'How long to sleep, in seconds',
			},
		},
		query       => -> %args {
			my $seconds = %args<seconds> // 0;
			# Bool excluded explicitly: True is an Int enum and would
			# otherwise pass the Numeric test and sleep for one second.
			die "slow needs a number of seconds, got {$seconds.raku}"
				unless $seconds ~~ Numeric && $seconds !~~ Bool;
			die "slow will not sleep for a negative time ($seconds)"
				if $seconds < 0;
			sleep $seconds;
			%( slept => $seconds );
		};

	$registrar.tool: 'count',
		description => 'Return how many times this tool has been called.',
		query       => -> %args { %( n => ++$!counter ) };
}
