  BEGIN { pattern = ENVIRON["PATTERN"] }
  NR == FNR { name[$1] = $2; next }
  # Page starts are no code of their own: the 4 KiB table is left as it is.
  /^== / { pages = ($0 ~ /4 KiB pages/) }
  pages { print; next }
  {
    extra = ""; s = $0
    while (match(s, pattern)) {
      a = substr(s, RSTART + skip, RLENGTH - skip)
      if ((a in name) && !(a in shown)) { extra = extra "  [" a " = " name[a] "]"; shown[a] = 1 }
      s = substr(s, RSTART + RLENGTH)
    }
    delete shown
    print $0 extra
  }
