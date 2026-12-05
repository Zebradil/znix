# Journal filter for `claude remote-control` without a terminal: the server
# reprints its status block about once a second. Prints each distinct line
# once, colour codes stripped and terminal links (OSC 8) as "text url".
{
  gsub(/\033\[[0-9;?]*[A-Za-z]/, "")
  $0 = gensub(/\033\]8;;([^\007]*)\007([^\033]*)\033\]8;;\007/, "\\2 \\1", "g")
}
NF && !seen[$0]++ { print; fflush() }
