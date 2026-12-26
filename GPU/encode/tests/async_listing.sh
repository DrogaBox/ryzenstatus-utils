#!/bin/zsh
# async_listing.sh <async_test binary> <work dir>: disassembles the async cave
# and sites (plug-in at 0, cave at 0x40000), with every jump, call and
# rip-relative target written as its absolute address, and compares the
# listing with tests/async_listing.txt.
emulate -L zsh
setopt err_exit pipe_fail
t=$1 w=$2
golden=${0:A:h}/async_listing.txt
typeset -A base=(cave 0x40000 s_enc 0xb280 s_skip 0xb437 s_wait 0xb4f7
  s_complete 0xb5be s_dtor 0xbdd6 s_pts 0xb2aa)
# 15.8.2 to 15.8.5: same pieces at other places. Each target in its listing is
# renamed to the 26.7.3 address of the same instruction (the functions were
# compared byte for byte, rel32 fields aside), so it must give the same text.
typeset -A base158=(cave 0x40000 s_enc 0xb4fc s_skip 0xb6b3 s_wait 0xb773
  s_complete 0xb83a s_dtor 0xc044 s_pts 0xb526)
map158='s/\b0x2903a\b/0x28450/g; s/\b0x2902e\b/0x28444/g; s/\b0xb502\b/0xb286/g;
  s/\b0xb840\b/0xb5c4/g; s/\b0xc04a\b/0xbddc/g; s/\b0xe4fe\b/0xe286/g; s/\b0xb539\b/0xb2bd/g;
  s/\b0xb7e5\b/0xb569/g; s/\b0xf580\b/0xf094/g; s/\b0xed4e\b/0xe9a2/g; s/\b0xca0f\b/0xc79b/g;
  s/\b0x33bc8\b/0x33bc0/g; s/\b0xb773\b/0xb4f7/g'

listing() {  # listing <uuid or ""> <base array name> <out>
  $t $w/async.s ${1:+$1} >/dev/null
  xcrun clang -arch x86_64 -c $w/async.s -o $w/async.o
  local heads=$(xcrun llvm-objdump --section-headers $w/async.o) sec vma
  : > $3
  for sec in cave s_enc s_skip s_wait s_complete s_dtor s_pts; do
    vma=$(print -r -- $heads | awk -v s=$sec '$2 == s { print $4 }')
    print "== $sec" >> $3
    xcrun llvm-objdump -d --no-show-raw-insn --no-leading-addr --section=$sec $w/async.o |
      grep -E '^[[:space:]]+[a-z]' | grep -v int3 |
      perl -ne 'use integer; BEGIN { $d = hex(shift) - hex(shift) } chomp; s/^\s+//; s/\s+/ /g;
        s/ ## imm = 0x[0-9A-F]+$//;
        if (/^((?:j\w+|callq) )(0x[0-9a-f]+) <.*>$/) { $_ = sprintf("%s0x%x", $1, (hex($2) + $d) & 0xffffffff) }
        elsif (/^(\S+ )-?0x[0-9a-f]+\(%rip\)(.*?) ## (0x[0-9a-f]+) <.*>$/) { $_ = sprintf("%s[0x%x]%s", $1, (hex($3) + $d) & 0xffffffff, $2) }
        print "$_\n"' ${${(P)2}[$sec]} 0x$vma >> $3
  done
}

rc=0
listing "" base $w/async_listing.txt
if cmp -s $w/async_listing.txt $golden; then
  print "async listing: matches tests/async_listing.txt"
else
  diff $golden $w/async_listing.txt | head -20 || true
  print "async listing: DIFFERS from tests/async_listing.txt"
  rc=1
fi
for b in FD24EB7C-0B0E-3438-A43B-133E93E94EFA:15.8.2/15.8.3 BD9B4E83-2270-3E43-8187-C83BB3C7E50C:15.8.4/15.8.5; do
  listing ${b%%:*} base158 $w/async_listing_158.txt
  perl -pe "$map158" $w/async_listing_158.txt > $w/async_listing_158_as267.txt
  if cmp -s $w/async_listing_158_as267.txt $golden; then
    print "async listing ${b#*:}: same instructions as 26.7.3"
  else
    diff $golden $w/async_listing_158_as267.txt | head -20 || true
    print "async listing ${b#*:}: DIFFERS from 26.7.3"
    rc=1
  fi
done
exit $rc
