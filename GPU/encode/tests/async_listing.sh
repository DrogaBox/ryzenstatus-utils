#!/bin/zsh
# async_listing.sh <async_test binary> <work dir>: disassembles the async cave
# and sites (plug-in at 0, cave at 0x40000), with every jump, call and
# rip-relative target written as its absolute address, and compares the
# listing with tests/async_listing.txt.
emulate -L zsh
setopt err_exit pipe_fail
t=$1 w=$2
$t $w/async.s >/dev/null
xcrun clang -arch x86_64 -c $w/async.s -o $w/async.o
typeset -A base=(cave 0x40000 s_enc 0xb280 s_skip 0xb437 s_wait 0xb4f7
  s_complete 0xb5be s_dtor 0xbdd6 s_pts 0xb2aa)
heads=$(xcrun llvm-objdump --section-headers $w/async.o)
: > $w/async_listing.txt
for sec in cave s_enc s_skip s_wait s_complete s_dtor s_pts; do
  vma=$(print -r -- $heads | awk -v s=$sec '$2 == s { print $4 }')
  print "== $sec" >> $w/async_listing.txt
  xcrun llvm-objdump -d --no-show-raw-insn --no-leading-addr --section=$sec $w/async.o |
    grep -E '^[[:space:]]+[a-z]' | grep -v int3 |
    perl -ne 'use integer; BEGIN { $d = hex(shift) - hex(shift) } chomp; s/^\s+//; s/\s+/ /g;
      s/ ## imm = 0x[0-9A-F]+$//;
      if (/^((?:j\w+|callq) )(0x[0-9a-f]+) <.*>$/) { $_ = sprintf("%s0x%x", $1, (hex($2) + $d) & 0xffffffff) }
      elsif (/^(\S+ )-?0x[0-9a-f]+\(%rip\)(.*?) ## (0x[0-9a-f]+) <.*>$/) { $_ = sprintf("%s[0x%x]%s", $1, (hex($3) + $d) & 0xffffffff, $2) }
      print "$_\n"' ${base[$sec]} 0x$vma >> $w/async_listing.txt
done
if cmp -s $w/async_listing.txt ${0:A:h}/async_listing.txt; then
  print "async listing: matches tests/async_listing.txt"
else
  diff ${0:A:h}/async_listing.txt $w/async_listing.txt | head -20
  print "async listing: DIFFERS from tests/async_listing.txt"
  exit 1
fi
