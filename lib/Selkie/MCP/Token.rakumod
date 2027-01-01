=begin pod

=head1 NAME

Selkie::MCP::Token - a bearer token for the loopback endpoint: make one, keep it, compare it safely

=head1 SYNOPSIS

=begin code :lang<raku>

use Selkie::MCP::Token;

# One token per user, kept beside the app's other state. Created on
# first run with 32 bytes of CSPRNG entropy and mode 0600; reused
# verbatim ever after.
my $token = load-or-create($*HOME.add('.myapp/mcp-token'));

say $token.chars;              # 64  (32 bytes, hex)

# What the endpoint does with it, on every request:
my $offered = ($request.header('Authorization') // '').subst(/^ 'Bearer '/, '');
unless constant-time-eq($offered, $token) {
    response.status = 401;
}

# And what the user pastes into their MCP client:
say "claude mcp add --transport http myapp http://127.0.0.1:7440/mcp \\";
say "    --header \"Authorization: Bearer $token\"";

=end code

=head1 DESCRIPTION

Three subs, all exported, and between them the whole of the endpoint's
authentication story:

=item C<random-hex> — B<cryptographically secure> random bytes, as
lowercase hex. C</dev/urandom> where there is one, C<BCryptGenRandom>
on Windows, and B<nothing else>: there is no C<rand> fallback, because a
token an attacker can predict is worse than a token that failed to
generate.
=item C<load-or-create> — the file the token lives in, created on first
call and reused after.
=item C<constant-time-eq> — the comparison, whose running time does not
depend on how many leading characters matched.

=head2 Why a token at all, on loopback

C<127.0.0.1> is not a permission boundary. Every process running as the
user can reach it, and so can any web page the user has open: a browser
will happily C<POST> to a loopback port from any origin, which is what
DNS-rebinding attacks are made of. L<MCP::Server::HTTP> checks C<Origin>
for exactly that reason, and the bearer token is the other half — it
stops a local process that is not the MCP client the user configured
from reading their live application state.

The threat model this defends is "anything on this machine that is not
the client the user set up". It is B<not> a defence against a process
that can read the token file, which by construction is any process
running as the same user. That is the accepted limit of a
single-user loopback design, and the reason the file is created 0600.

=head2 The Windows twin

C</dev/urandom> does not exist on Windows, so C<random-hex> has a second
implementation there: C<BCryptGenRandom> from C<bcrypt.dll>, called with
a null algorithm handle and C<BCRYPT_USE_SYSTEM_PREFERRED_RNG>, which is
the documented way to ask for the system CSPRNG without opening an
algorithm provider first.

Both branches are compiled into every build and the choice is made at
runtime from C<$*DISTRO.is-win>. Neither is a fallback for the other:
each is the right primitive on its platform, and a failure on either
side is fatal rather than silently degrading to something weaker.

=head2 The token file

C<load-or-create> is idempotent and safe to call at every start-up:

=item File missing, or present but empty — a fresh token is generated,
the parent directory is created if it is not there, the token is
written, and (where file modes exist) the file is set to C<0600>.
=item File present with a token in it — that token comes back,
whitespace-trimmed. It is B<validated>: a file whose contents are not an
even number of hex digits is an error, not something to overwrite.
Silently replacing it would lock out an MCP client that was working five
minutes ago, and leave nobody any the wiser about what corrupted it.

The mode is set when the file is B<created>. An existing file's mode is
left alone — a user who deliberately loosened or tightened it means it,
and rewriting other people's permissions on every launch is not this
module's business.

=head1 ERRORS

=item C<random-hex> dies when C<$bytes> is not positive, when
C</dev/urandom> cannot be opened or returns short, or when
C<BCryptGenRandom> returns a non-zero C<NTSTATUS> (reported in hex, as
Microsoft documents them).
=item C<load-or-create> dies when the existing file is not valid hex
(naming the path and what it found), when the path names a directory,
and lets any C<IO> failure — unreadable file, uncreatable directory,
full disk — propagate as itself.

=head1 SEE ALSO

=item L<Selkie::MCP::Endpoint> — the C<401> that calls C<constant-time-eq>
=item L<Selkie::MCP> — the umbrella, and the place to start reading

=end pod

use NativeCall;

unit module Selkie::MCP::Token;

# BCRYPT_USE_SYSTEM_PREFERRED_RNG: "use the system-preferred random
# number generator algorithm", which is what lets hAlgorithm be NULL.
my constant BCRYPT-USE-SYSTEM-PREFERRED-RNG = 0x00000002;

# STATUS_SUCCESS. Every other NTSTATUS is a failure.
my constant STATUS-SUCCESS = 0;

# The Windows CSPRNG. The string form of `is native` is deliberate: it
# mangles to `bcrypt.dll` on Windows, where a Callable resolver would be
# passed to LoadLibrary verbatim and would have to spell the extension
# itself. Declared unconditionally and called only on Windows -- a
# native sub binds its library on first CALL, so this costs a POSIX
# process nothing.
sub BCryptGenRandom(Pointer, Buf, uint32, uint32 --> int32)
	is native('bcrypt') { * }

# The lowercase hex alphabet, and nothing else: a token file is written
# by this module and read back by it, so "some other program's idea of
# hex" is not a case worth accepting.
my regex hex-token { ^ <[0..9a..f]>+ $ }

#|( C<$bytes> bytes of cryptographically secure randomness, as
    lowercase hex -- so the returned string is C<2 * $bytes> characters
    long.

        my $token = random-hex(32);      # 64 hex characters, 256 bits
        my $short = random-hex(8);       # 16 hex characters, 64 bits

    Reads C</dev/urandom> on POSIX and calls C<BCryptGenRandom> on
    Windows. There is no third branch: if the platform's CSPRNG cannot
    be reached, this dies. )
our sub random-hex(Int:D $bytes --> Str:D) is export {
	die "random-hex needs a positive number of bytes, got $bytes."
		unless $bytes > 0;

	my $raw = $*DISTRO.is-win ?? windows-random($bytes) !! urandom($bytes);

	die "The system random number generator returned {$raw.elems} bytes "
	  ~ "where $bytes were asked for."
		unless $raw.elems == $bytes;

	$raw.list.map(*.fmt('%02x')).join;
}

#|( The token in C<$file>, generating and storing one first if there
    is not one there yet.

        my $token = load-or-create($*HOME.add('.myapp/mcp-token'));
        my $wider = load-or-create($path, bytes => 64);   # 512 bits

    Idempotent: call it at every start-up and the same token comes back
    for the life of the file. See L<#The token file> for exactly when it
    writes and what it refuses. )
our sub load-or-create(IO::Path:D $file, Int:D :$bytes = 32 --> Str:D) is export {
	if $file.e && !$file.d {
		my $existing = $file.slurp.trim;
		if $existing.chars {
			die "The MCP token file {$file.absolute} does not contain a "
			  ~ "token: expected an even number of lowercase hex digits, "
			  ~ "found {$existing.chars} character(s) starting "
			  ~ "{$existing.substr(0, 8).raku}. Delete the file to have a "
			  ~ "new token generated, or put the old one back."
				unless $existing ~~ &hex-token && $existing.chars %% 2;
			return $existing;
		}
	}

	die "The MCP token path {$file.absolute} is a directory, not a file."
		if $file.d;

	my $parent = $file.parent;
	$parent.mkdir unless $parent.d;

	my $token = random-hex($bytes);
	$file.spurt($token);

	# Modes exist on POSIX and are a read-only bit on Windows, where
	# .chmod cannot express "owner only" and the file is protected by
	# the user profile's ACL instead. Guarded rather than tried-and
	# -ignored: a chmod that silently did nothing would be worse
	# documentation than a branch that says why.
	$file.chmod(0o600) unless $*DISTRO.is-win;

	$token;
}

#|( True when the two strings are equal, compared in time that does not
    depend on how many leading bytes matched.

        constant-time-eq($offered, $expected);

    An ordinary C<eq> returns at the first differing byte, and the time
    it took says how long the matching prefix was. Repeat that with
    enough guesses and the secret falls out one byte at a time. This
    compares every byte of C<$b> unconditionally, folding the result
    together, and folds the length difference in as well.

    Both arguments are compared as UTF-8 bytes, so it is safe on
    non-ASCII input; tokens from C<random-hex> are ASCII, but the value
    on the other side comes off the wire and may be anything at all. )
our sub constant-time-eq(Str:D $a, Str:D $b --> Bool:D) is export {
	my $ba = $a.encode('utf-8');
	my $bb = $b.encode('utf-8');

	# The reference shape (CPython's hmac.compare_digest, and every
	# careful implementation since): the loop always runs $bb.elems
	# times and always indexes in range. When the lengths differ, $bb is
	# compared against ITSELF -- so the answer is already decided by the
	# seeded 1, and the running time still depends only on $bb's length
	# rather than on $ba's contents.
	my $same-length = $ba.elems == $bb.elems;
	my $left        = $same-length ?? $ba !! $bb;
	my int $result  = $same-length ?? 0 !! 1;

	for ^$bb.elems -> $i {
		$result = $result +| ($left[$i] +^ $bb[$i]);
	}

	$result == 0;
}

# --- The two CSPRNG twins ---

#| POSIX: the kernel's own entropy pool. Opened per call rather than
#| held open -- a token is generated once per process at most, and a
#| long-lived fd on /dev/urandom buys nothing but a descriptor to leak.
my sub urandom(Int:D $bytes --> Blob) {
	# .open hands back an unthrown Failure rather than throwing, so the
	# check is `without` (not `without $handle.defined`, which is always
	# True) and the reason is dug out of the Failure by hand.
	my $handle = '/dev/urandom'.IO.open(:bin, :r);
	without $handle {
		die "Could not open /dev/urandom to generate an MCP token: "
		  ~ ($handle.?exception.?message // 'the device could not be opened');
	}

	LEAVE { .close with $handle }

	my $out = buf8.new;
	# A read from /dev/urandom of this size does not short-read on any
	# kernel this runs on -- but "does not" is not "cannot", and a
	# silently short token is a weak token, so the loop is real. The
	# bound is on ATTEMPTS, not on time: a device that returns nothing
	# is a device that will keep returning nothing.
	for ^8 {
		last if $out.elems >= $bytes;
		my $chunk = $handle.read($bytes - $out.elems);
		last unless $chunk.defined && $chunk.elems;
		$out.append($chunk);
	}

	die "/dev/urandom returned {$out.elems} of $bytes requested bytes."
		unless $out.elems == $bytes;

	$out;
}

#| Windows: BCryptGenRandom with a null algorithm handle and
#| BCRYPT_USE_SYSTEM_PREFERRED_RNG, which is the documented shorthand
#| for "the system CSPRNG" and needs no BCryptOpenAlgorithmProvider.
my sub windows-random(Int:D $bytes --> Blob) {
	# buf8.allocate zeroes the storage, and NativeCall passes a Buf as a
	# live pointer to it, so the call writes straight into what we hand
	# back. Pointer (the type object) marshals to NULL for hAlgorithm.
	my $out = buf8.allocate($bytes);
	my $status = BCryptGenRandom(
		Pointer, $out, $bytes, BCRYPT-USE-SYSTEM-PREFERRED-RNG,
	);

	# NTSTATUS is signed and Microsoft documents the codes in hex, so
	# report it the way the reader will have to search for it.
	die "BCryptGenRandom failed with NTSTATUS 0x{($status +& 0xFFFFFFFF).fmt('%08x')} "
	  ~ "while generating an MCP token."
		unless $status == STATUS-SUCCESS;

	$out;
}
