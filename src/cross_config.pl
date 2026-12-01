#!/usr/bin/env perl
# perl-cross config.sh fixup for the unpins single-binary VFS build.
#
# Cross targets (when the build host can't execute the target) use perl-cross,
# whose own ./configure IGNORES perl's config.over -- the mechanism the native
# build uses to pin @INC and the install tree. So we apply the same two transforms
# straight to the generated config.sh; the caller then regenerates config.h +
# Makefile.config from it:
#   - runtime @INC (*exp vars)  -> /zip/share/perl5/...   (served by the VFS)
#   - install + lib dirs        -> $out/share/perl5/...   (harvestable tree;
#                                  perl-cross defaults install to lib/perl5)
# This mirrors `zipConfigOver` (the native config.over) exactly. usesitecustomize
# is already 'define' (a configure flag perl-cross honours), so it's left as-is.
use strict;
use warnings;
my $f = shift or die "usage: cross_config.pl <config.sh> [musl|darwin]\n";
my $libc = shift // '';
# perl-cross cannot run the locale probes and hardcodes glibc's answers: an
# LC_ALL of name=value pairs. musl and darwin write a mixed LC_ALL as positional
# names, so the guess panics perl on any mixed locale. These are what perl's own
# Configure finds natively on each libc.
my %common = (
    d_perl_lc_all_uses_name_value_pairs => "'undef'",
    d_perl_lc_all_separator => "'define'",
    d_perl_lc_all_category_positions_init => "'define'",
    d_has_C_UTF8 => "'true'",
    d_lc_monetary_2008 => "'define'",
    d_wctomb => "'define'",   # perl-cross's probe of it is malformed
);
my %libc = (
    musl => {
        perl_lc_all_separator => q{'";"'},
        perl_lc_all_category_positions_init => "'{ 0, 1, 2, 3, 4, 5 }'",
        d_setlocale_accepts_any_locale_name => "'define'",
    },
    darwin => {
        perl_lc_all_separator => q{'"/"'},
        perl_lc_all_category_positions_init => "'{ 1, 2, 3, 4, 5, 6 }'",
    },
);
die "unknown libc '$libc'\n" if $libc ne '' && !$libc{$libc};
my %set = $libc ? (%common, %{ $libc{$libc} }) : ();
open my $in, '<', $f or die "$f: $!";
my @out;
while (<$in>) {
    if (/^(?:privlibexp|archlibexp|sitelibexp|sitearchexp|vendorlibexp|vendorarchexp)=/) {
        # absolute runtime @INC root -> the /zip VFS mount (keep the suffix)
        s{='[^']*?/lib/perl5}{='/zip/share/perl5};
    } elsif (/^(?:install)?(?:priv|site|vendor|arch)\w*='/) {
        # install + lib dirs: land the harvestable tree under share/perl5
        s{/lib/perl5}{/share/perl5}g;
    }
    if (/^(\w+)=/ && exists $set{$1}) {
        $_ = "$1=" . delete($set{$1}) . "\n";
    }
    push @out, $_;
}
close $in;
push @out, map { "$_=$set{$_}\n" } sort keys %set;
open my $w, '>', $f or die "$f: $!";
print $w @out;
close $w;
