#!/usr/bin/env bash
# Usage: cut-to.sh <chars> < in > out   (cuts, closes an open code fence, marks the cut)
set -euo pipefail

perl -CS -0777 -e '
  $n = shift; $t = <STDIN>; $cut = length($t) > $n; $t = substr($t, 0, $n) if $cut;
  for (split /\n/, $t, -1) {
    if ($c) { $c = "" if /^ {0,3}\Q$c\E{$l,}[ \t\r]*$/; next }
    next unless /^ {0,3}(`{3,}|~{3,})(.*)$/ && !(substr($1, 0, 1) eq "`" && $2 =~ /`/);
    ($c, $l) = (substr($1, 0, 1), length $1);
  }
  $t .= ($t =~ /\n\z/ ? "" : "\n") . ($c x $l) . "\n" if $c;
  $t .= "\n[cut: too long for one comment]\n" if $cut;
  print $t' "${1:?usage: cut-to.sh <chars>}"
