=begin pod

=head1 NAME

Selkie::MCP::Toolkit - the role an app composes to publish tools over MCP

=head1 SYNOPSIS

=begin code :lang<raku>

use Selkie::MCP::Toolkit;
use Selkie::MCP::Registrar;

#| Everything this app is willing to tell an MCP client about the
#| budget it currently has open.
unit class My::App::Budget::Toolkit does Selkie::MCP::Toolkit;

# The live objects the queries read. Captured here, at construction,
# because a query runs on the loop thread and that is the only thread
# allowed to touch them.
has $.workspace is required;

method default-prefix(--> Str) { 'budget' }

method register(Selkie::MCP::Registrar:D $registrar) {
    $registrar.tool: 'summary',
        description => 'Money left to assign, cash on hand, and how much is overspent.',
        params      => {
            period => {
                type        => 'string',
                description => 'Budget period as YYYY-MM-DD; defaults to the open one',
            },
        },
        query       => -> %args {
            my $view = $!workspace.view(%args<period>);
            {
                period           => $view.period,
                ready_to_assign  => $view.ready-to-assign,      # integer pence
                cash_balance     => $view.cash-balance,
                overspent_count  => $view.overspent.elems,
            };
        };

    $registrar.tool: 'periods',
        description => 'Every budget period this file knows about, newest first.',
        query       => -> %args {
            { periods => $!workspace.periods.map({ .id }).List };
        };
}

=end code

Plug it into a bridge and it is on the wire:

=begin code :lang<raku>

my $bridge = Selkie::MCP::Bridge.new;
$bridge.register($store);
$bridge.plug(My::App::Budget::Toolkit.new(:$workspace));

say $bridge.tools.map(*<name>).join(', ');   # budget_periods, budget_summary

=end code

=head1 DESCRIPTION

A toolkit is a self-contained bundle of tools that a Selkie app can
publish. It is the only piece of the MCP story an application author
normally writes: everything else — the rendezvous with the loop thread,
the HTTP endpoint, the bearer token — is L<Selkie::MCP::Bridge> and
L<Selkie::MCP::Endpoint>'s business.

Composing the role costs nothing at load time. It pulls in
L<Selkie::MCP::Registrar> and nothing else: no MCP, no Cro, no sockets.
A class that C<does> it can be constructed, called and unit-tested
without any of that being installed, let alone running — hand it a
C<Selkie::MCP::Registrar.new> and assert on C<.entries>.

=head2 What a toolkit owes its queries

Every C<query> a toolkit registers runs B<on the Selkie loop thread>,
synchronously, inside a store effect. That is a privilege and a
constraint at the same time:

=item The privilege: it may read anything the loop thread may read —
the workspace, a derived view, a widget's current selection, a database
handle pinned to that thread. None of that is reachable from the Cro
thread the MCP request arrived on, which is exactly why the bridge
exists.

=item The constraint: it must return B<promptly> and it must return
B<plain data>. No C<sleep>, no C<await>, no C<start>, no synchronous
network or disk call that could stall. The UI is not drawing while a
query runs.

Hold the live objects as attributes, set at construction, and close over
C<self> in the query blocks. See L<Selkie::MCP::Registrar>'s "The query
contract" for the full rules, including what happens when a query
throws (it becomes an C<isError> result carrying the exception's
message, which is the right way to say "no such category").

=head2 Naming

C<default-prefix> is what the toolkit is called when nobody says
otherwise: C«$bridge.plug($kit)» uses it, C«$bridge.plug($kit, :prefix<other>)»
overrides it, and C«$bridge.plug($kit, prefix => '')» turns prefixing
off entirely. C<:prefix> wins whenever it is B<defined>, and an empty
string is defined — so passing an undefined C<Str> is the same as not
passing one at all, and falls back here.

Return an undefined C<Str> — which is what the default implementation
does — when the toolkit is the app's only one and its tool names are
already distinctive. Return something short and lowercase otherwise.
Tool names reach a model as part of its prompt, and C<budget_summary>
buys a great deal of clarity over C<summary> for two characters more
than C<b_summary>.

B<Tool names are public API the moment a client is configured against
them.> A renamed tool is a broken integration; add, do not rename.

=head2 Testing a toolkit

The role's whole point is that this works with nothing else running:

=begin code :lang<raku>

use Test;
use Selkie::MCP::Registrar;
use My::App::Budget::Toolkit;

my $registrar = Selkie::MCP::Registrar.new(prefix => 'budget');
My::App::Budget::Toolkit.new(workspace => FakeWorkspace.new).register($registrar);

is $registrar.entries.map(*<name>).sort.List, <budget_periods budget_summary>.List,
    'both tools are registered, under the prefix';

my %summary = $registrar.entries.first(*<name> eq 'budget_summary');
is-deeply %summary<query>(%()), { period => '2026-09-01', … }, 'summary reads the workspace';

done-testing;

=end code

=head1 ERRORS

The role itself raises none. Its stubbed C<register> is a composition
requirement: a class that composes C<Selkie::MCP::Toolkit> without
defining C<register> fails to compile, with Rakudo naming the missing
method. Everything a C<register> body can get wrong — a bad tool name, a
malformed parameter spec, a non-C<Bool> annotation — is caught and
reported by L<Selkie::MCP::Registrar>.

=head1 SEE ALSO

=item L<Selkie::MCP::Registrar> — what C<register> writes into
=item L<Selkie::MCP::Bridge> — C<plug> a toolkit, and it is on the wire
=item L<Selkie::MCP::Test::Kit> — a tiny worked example that ships here
=item L<Selkie::MCP> — the umbrella, and the place to start reading

=end pod

use Selkie::MCP::Registrar;

unit role Selkie::MCP::Toolkit;

#|( Register everything this toolkit provides on C<$registrar>.

    Required: a class composing this role must define it. The registrar
    applies the plug-time prefix to every name it is given, so a body
    writes bare names and never concatenates one itself.

        method register(Selkie::MCP::Registrar:D $registrar) {
            $registrar.tool: 'summary',
                description => 'What the app is showing right now.',
                query       => -> %args { $!view.snapshot };
        }

    Called once, on whatever thread called C«$bridge.plug» — normally
    the loop thread at app-build time. The C<query> closures it
    registers are the things that run later, on the loop thread, when a
    client calls. )
method register(Selkie::MCP::Registrar:D $registrar) { ... }

#|( Prefix applied when C<plug> is called without an explicit
    C<:prefix>. An undefined value means "no prefix by default", which
    is what this default implementation returns.

        method default-prefix(--> Str) { 'budget' }

    Override it in any toolkit an app might ever run alongside another. )
method default-prefix(--> Str) { Str }
