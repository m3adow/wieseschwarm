#!/usr/bin/env bash
# Usage: sanitize.sh <in> <out>
set -euo pipefail

in=${1:?usage: sanitize.sh <in> <out>}
out=${2:?usage: sanitize.sh <in> <out>}
if [[ ! -s $in ]]; then
  echo "input missing or empty: $in" >&2
  exit 1
fi

perl -MEncode -0777 -e '
  my $s = decode("UTF-8", <STDIN>);
  $s =~ s/&(?:#0*64(?![0-9])|#x0*40(?![0-9a-f])|commat);?/@/gi;
  $s =~ s/(?<![A-Za-z0-9])@(?=[A-Za-z0-9&])/@\x{200B}/g;
  $s =~ s/<!--/<!\x{200B}--/g;
  my $b = encode("UTF-8", $s);
  if (length($b) > 60000) {
    $b = substr($b, 0, 60000);
    $b = encode("UTF-8", decode("UTF-8", $b, Encode::FB_QUIET));
  }
  print $b;
' < "$in" > "$out" || { rm -f "$out"; exit 1; }
