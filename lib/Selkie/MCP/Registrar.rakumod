=begin pod

=head1 NAME

Selkie::MCP::Registrar - collect one toolkit's tools, under one prefix

=head1 SYNOPSIS

=begin code :lang<raku>

use Selkie::MCP::Registrar;

# A registrar is handed to a toolkit's `register` method; you rarely
# build one yourself (Selkie::MCP::Bridge.plug does it for you). Here is
# one built by hand, so the whole shape is on one page.
my $registrar = Selkie::MCP::Registrar.new(prefix => 'budget');

my %totals = groceries => 12_50, rent => 800_00;

$registrar.tool: 'envelope',
    description => 'What is left in one envelope, in pence.',
    params      => {
        name => {
            type        => 'string',
            description => 'Envelope name, as shown in the sidebar',
            required    => True,
        },
    },
    query       => -> %args {
        my $name = %args<name> // '';
        %totals{$name}:exists
            ?? { name => $name, available => %totals{$name} }
            !! { error => "no envelope called '$name'" };
    };

say $registrar.prefixed('envelope');      # budget_envelope
say $registrar.entries.elems;             # 1

my %entry = $registrar.entries[0];
say %entry<name>;                         # budget_envelope
say %entry<annotations><readOnlyHint>;    # True   (defaulted)
say %entry<query>(%( name => 'rent' ));   # {available => 80000, name => rent}

=end code

=head1 DESCRIPTION

A registrar is the object a L<Selkie::MCP::Toolkit> writes its tools
into. It does three jobs and no others:

=item B<Naming.> Every tool it is given comes back out under the
registrar's prefix — C<budget> plus C<envelope> is C<budget_envelope> —
so two toolkits that both call a tool C<summary> can live on the same
server. See L<#Prefixes>.

=item B<Validation.> Names, parameter specs and annotation types are
checked B<at registration>, where the offending line is still on
screen, rather than at C<start> — or, worse, on the wire, where a
mistyped C<< readOnlyHint => 'true' >> reads as set to every human and
tests as unset to every batch scheduler. See L<#Errors>.

=item B<Snapshotting.> C<entries> hands back immutable copies. A
registrar is read by another thread (the endpoint builds its catalog off
it) and nothing a caller does to what it was given can reach back into a
registration.

It deliberately does B<not> know about MCP, HTTP, Cro or
L<Selkie::Store>. It is a list of validated tool descriptions, and that
is all it is — which is what makes toolkits testable without a server,
a socket or a running app.

=head2 The query contract

C«query => -> %args { … }» is called with B<one positional Hash> — the
arguments the MCP client sent, already decoded from JSON — and returns
B<plain data>: a C<Hash>, a C<List>, a C<Str>, a C<Numeric> or a
C<Bool>. That return value is what the client sees.

Three rules come with it, and all three are about I<where> it runs:

=item It runs B<on the Selkie loop thread>, inside an effect, with the
store mid-tick. That is the whole point — it is the only thread allowed
to read a widget tree, a derived view, or anything else the app builds
outside the store. Capture what it needs by closure when the toolkit is
constructed.

=item It must B<not block> — no C<sleep>, no C<await>, no synchronous
network call. Every millisecond it spends is a millisecond the UI is not
drawing. L<Selkie::MCP::Bridge> puts a timeout around the whole
rendezvous, so a slow query is answered with an error rather than
hanging a client, but the frame it stalled is gone either way.

=item It must B<not spawn> — no C<start>, no C<Thread.start>. If the
answer genuinely is not available synchronously, the tool is the wrong
shape for it: return what I<is> known and let the client ask again.

Throwing from a query is fine, and is the normal way to report "you
asked for something that does not exist". The bridge turns the exception
into an MCP C<isError> result carrying its message, so C«die "no
envelope called 'foo'"» reaches the client verbatim.

=head2 Prefixes

C<prefix> may be undefined, which means no prefix at all: C<prefixed>
returns the name it was given, unchanged. That is right for an app with
exactly one toolkit, and wrong the moment there are two.

C<sep> is the joiner, C<_> by default, because MCP tool names are
C«[A-Za-z0-9_-]» and C<_> is the convention every published pack uses.

The prefixed name is validated too, not just the bare one: a 120-character
prefix on a 20-character tool makes a name no MCP server will accept, and
finding that out at registration beats finding it out at C<start>.

=head1 ERRORS

Everything here dies, loudly, naming the value that caused it:

=item An invalid tool name — anything outside C«[A-Za-z0-9_-]**1..128».
=item A duplicate tool name within one registrar.
=item A prefixed name that no longer fits the 1..128 budget.
=item A parameter spec that is not a Hash, has no C<type>, has a C<type>
outside C«string integer number boolean array object», or carries a key
that is not C<type>, C<description> or C<required>. An C<enum> quietly
dropped on the floor is a tool that documents a constraint it does not
have.
=item An annotation among the four the spec types — C<readOnlyHint>,
C<destructiveHint>, C<idempotentHint>, C<openWorldHint> — whose value is
not a C<Bool>. Other annotation keys travel untouched: the object is
open, and a pack author with a hint of their own is not making a
mistake.
=item A prefix or separator that is not itself name-safe.

=head1 SEE ALSO

=item L<Selkie::MCP::Toolkit> — the role that writes into a registrar
=item L<Selkie::MCP::Bridge> — builds one registrar per plugged toolkit
=item L<Selkie::MCP> — the umbrella, and the place to start reading

=end pod

unit class Selkie::MCP::Registrar;

# MCP names the same characters MCP::Server does, and for the same
# reason: this is what the 2026-07-28 schema allows in a tool name.
my regex mcp-name { ^ <[A..Za..z0..9_\-]> ** 1..128 $ }

# The JSON Schema types a parameter may declare. Deliberately the exact
# set MCP::Server's input-schema builder understands -- a type it does
# not understand becomes a property nothing validates.
my constant PARAM-TYPES = <string integer number boolean array object>;
my constant PARAM-TYPE-SET = PARAM-TYPES.Set;

# The three keys a parameter spec may carry. MCP::Server::Tool's
# input-schema builder publishes these three and, from MCP::Server
# 0.7.0 on, a `default` as well. `default` is deliberately not accepted
# here: the MCP::Server floor this dist supports (0.6.0) drops it
# silently, and an advertised default is a promise the handler has to
# keep, not a free annotation. Anything else is a typo or a JSON Schema
# feature this shape does not carry, and both are worth dying over.
my constant PARAM-KEYS = <type description required>;
my constant PARAM-KEY-SET = PARAM-KEYS.Set;

# The annotations the spec gives a type to. Checked here rather than at
# publication, exactly as MCP::Server does.
my constant ANNOTATION-BOOLS = <readOnlyHint destructiveHint idempotentHint openWorldHint>;

#| The annotations every tool gets unless it says otherwise. A Selkie
#| app's tools are overwhelmingly read-only inspections of live state,
#| and the two hints a host actually acts on (read-only + idempotent
#| licence a batch of calls at once) are true of them. A toolkit that
#| writes says so, per tool.
my constant %DEFAULT-ANNOTATIONS = Map.new(
	readOnlyHint    => True,
	idempotentHint  => True,
	destructiveHint => False,
	openWorldHint   => False,
);

#| Prefix applied to every name registered here, or an undefined value
#| for "no prefix". See L<#Prefixes>.
has Str $.prefix;

#| What joins the prefix to the name. C<_>, unless a toolkit has a
#| reason.
has Str:D $.sep = '_';

# Registration order is the order the entries come back in: a catalog
# that reorders itself between runs is a diff nobody asked for.
has @!entries;

# Prefixed name => True, so a duplicate is caught without walking the
# list.
has %!seen;

submethod TWEAK(--> Nil) {
	if $!prefix.defined && $!prefix.chars {
		die "Invalid MCP tool prefix '$!prefix': a prefix must be 1 to 128 "
		  ~ "characters of [A-Za-z0-9_-], because it becomes part of every "
		  ~ "tool name registered through this registrar."
			unless $!prefix ~~ &mcp-name;
	}
	die "Invalid MCP tool name separator '$!sep': the separator must be 1 to "
	  ~ "128 characters of [A-Za-z0-9_-] -- it sits between the prefix and "
	  ~ "the tool name, and the result has to be a legal MCP tool name."
		unless $!sep ~~ &mcp-name;
}

#|( Register one tool.

    C<$description> is required and C<&query> is required, both on
    purpose: a tool with no description is a tool no model will pick
    correctly, and a tool with no query is a name with nothing behind
    it.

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
                { accounts => $view.accounts(:$closed).map({ .to-hash }).List };
            };

    Pass C<annotations> for the tools the defaults are wrong for --
    C<< annotations => { readOnlyHint => False, destructiveHint => True } >>
    on anything that changes the app's state. Explicit values win over
    the defaults key by key, so naming one annotation does not throw the
    other three away.

    See L<#ERRORS> for everything this refuses. )
method tool(
	Str:D $name,
	Str:D :$description!,
	:%params,
	:%annotations,
	:&query!,
	--> Nil
) {
	die "Invalid MCP tool name '$name': MCP tool names are 1 to 128 "
	  ~ "characters of [A-Za-z0-9_-]."
		unless $name ~~ &mcp-name;

	my Str $full = self.prefixed($name);
	die "Invalid MCP tool name '$full': prefixing '$name' with '$!prefix' "
	  ~ "makes a name of {$full.chars} characters, and MCP tool names are 1 "
	  ~ "to 128. Shorten the prefix or the tool name."
		unless $full ~~ &mcp-name;

	die "Duplicate MCP tool '$full'"
	  ~ ($!prefix.defined && $!prefix.chars ?? " (prefix '$!prefix', tool '$name')" !! '')
	  ~ ": one registrar registers each name once. Rename one of them, or "
	  ~ "plug the second toolkit under a different prefix."
		if %!seen{$full};

	self!check-params($full, %params);
	my %resolved = self!resolve-annotations($full, %annotations);

	%!seen{$full} = True;
	my %entry =
		name        => $full,
		description => $description,
		params      => freeze(%params),
		annotations => freeze(%resolved),
		query       => &query;
	@!entries.push: %entry.Map;
}

#|( This registrar's name for C<$name>: the prefix, the separator and
    the name, or just the name when there is no prefix.

        Selkie::MCP::Registrar.new(prefix => 'budget').prefixed('summary');
        # budget_summary

        Selkie::MCP::Registrar.new.prefixed('summary');
        # summary

    Public because a toolkit sometimes needs to name its own tool in
    prose -- an C<instructions> string that says "call C<budget_periods>
    first" should not have to guess the prefix it was plugged under. )
method prefixed(Str:D $name --> Str:D) {
	$!prefix.defined && $!prefix.chars ?? $!prefix ~ $!sep ~ $name !! $name;
}

#|( Everything registered here, in registration order, as immutable
    snapshots:

        { name, description, params, annotations, query }

    C<name> is already prefixed. C<params> and C<annotations> are
    C<Map>s, all the way down -- a caller cannot reach back into a
    registration through what it was handed. C<query> is the C<Callable>
    itself, which is the one thing that cannot be copied and the one
    thing a caller is meant to invoke.

        for $registrar.entries -> %tool {
            say "{%tool<name>}: {%tool<description>}";
        }
)
method entries(--> List) { @!entries.List }

#| How many tools are registered. Cheaper than C«.entries.elems» when
#| the list itself is not wanted.
method elems(--> Int:D) { @!entries.elems }

method gist(--> Str:D) {
	my $where = $!prefix.defined && $!prefix.chars ?? " prefix=$!prefix" !! '';
	"Selkie::MCP::Registrar<{@!entries.elems} tools{$where}>";
}

# --- Validation ---

method !check-params(Str:D $tool, %params --> Nil) {
	for %params.keys.sort -> $field {
		my $spec = %params{$field};
		die "Invalid parameter '$field' for MCP tool '$tool': a parameter "
		  ~ "spec is a Hash of \{ type, description, required \}, got a "
		  ~ "{$spec.^name}."
			unless $spec ~~ Associative;

		# `my @` then `if @` rather than `if EXPR -> @list`: .sort returns
		# a Seq, and a Seq's truthiness is not "has elements".
		my @unknown = $spec.keys.grep({ !PARAM-KEY-SET{$_} }).sort;
		if @unknown {
			die "Unknown key(s) {@unknown.map(*.raku).join(', ')} in "
			  ~ "parameter '$field' of MCP tool '$tool'. A parameter spec "
			  ~ "carries only {PARAM-KEYS.join(', ')} -- anything else is "
			  ~ "dropped on the way to the input schema, so the tool would "
			  ~ "advertise a constraint it does not have.";
		}

		my $type = $spec<type>;
		die "Parameter '$field' of MCP tool '$tool' has no 'type'. Declare "
		  ~ "one of {PARAM-TYPES.join(', ')}."
			unless $type.defined;
		die "Parameter '$field' of MCP tool '$tool' has type "
		  ~ "{$type.raku}, which is not one of {PARAM-TYPES.join(', ')}."
			unless $type ~~ Str:D && PARAM-TYPE-SET{$type};

		my $desc = $spec<description>;
		die "Parameter '$field' of MCP tool '$tool' has a non-string "
		  ~ "'description' ({$desc.^name}). Descriptions travel to the "
		  ~ "client as JSON strings."
			if $desc.defined && $desc !~~ Str;

		my $required = $spec<required>;
		die "Parameter '$field' of MCP tool '$tool' has a 'required' that is "
		  ~ "not a Bool, got {$required.raku}. A truthy string reads as set "
		  ~ "to a human and tests as set to nobody."
			if ($spec<required>:exists) && $required !~~ Bool:D;
	}
}

method !resolve-annotations(Str:D $tool, %annotations --> Hash) {
	for ANNOTATION-BOOLS -> $key {
		next unless %annotations{$key}:exists;
		die "Invalid annotation '$key' for MCP tool '$tool': expected True "
		  ~ "or False, got {%annotations{$key}.raku}."
			unless %annotations{$key} ~~ Bool:D;
	}
	my %resolved = %DEFAULT-ANNOTATIONS.Hash;
	%resolved{$_} = %annotations{$_} for %annotations.keys;
	%resolved;
}

#|( Deep-freeze plain data into C<Map>s and C<List>s.

    C«%h.Map» freezes one level: the Map is immutable and its Hash
    values are not. An entry is read from another thread while the app
    that registered it keeps running, so one level is not enough. )
my sub freeze($value) {
	return $value.keys.map({ $_ => freeze($value{$_}) }).Map
		if $value ~~ Associative;
	# Str is Positional-ish in nobody's book, but Blob and Buf are, and
	# a caller who put one in a description does not want it exploded
	# into a list of integers.
	return $value.list.map({ freeze($_) }).List
		if $value ~~ Positional && $value !~~ Blob;
	$value;
}
