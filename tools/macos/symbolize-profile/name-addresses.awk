    BEGIN { split(list, rva, " "); i = 1; frames = 0 }
    function short(s) { sub(/::h[0-9a-f]+$/, "", s); return s }
    function where(s) {
      if (s ~ /^\?\?/) return ""
      sub(/:[0-9]+$/, "", s)
      gsub(/\\/, "/", s)
      if (match(s, /(crates|apps|library|crt)\/.*/)) s = substr(s, RSTART)
      return " (" s ")"
    }
    /^$/ {
      if (frames && inner !~ /^\?\?/) print rva[i] "\t" inner (frames > 1 ? " in " outer : "")
      i++; frames = 0; next
    }
    { fn = $0; getline loc; frames++; text = short(fn) where(loc); if (frames == 1) inner = text; outer = text }
