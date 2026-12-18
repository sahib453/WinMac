#!/bin/sh
# Scores the 5 s windows of a bench log: min, p5, p10, median, mean and the share of windows at 20, 25 and 30 fps.
#   tools/macos/score-bench.sh <bench log>        (DETAIL=1 also prints every window)
set -eu
LC_ALL=C; export LC_ALL
[ "$#" -gt 0 ] || { echo "usage: $0 <bench log> [more logs ...]" >&2; exit 2; }
status=0
for log in "$@"; do
  if awk -v name="${log##*/}" -v detail="${DETAIL:-}" '
    { gsub(/\033\[[0-9;]*m/, ""); sub(/\r$/, "") }
    /metal frame summary/ {
      fps = frame_ms = gpu_ms = ""
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^fps=[0-9]+(\.[0-9]+)?$/) fps = substr($i, 5)
        if ($i ~ /^frame_ms=[0-9]+(\.[0-9]+)?$/) frame_ms = substr($i, 10)
        if ($i ~ /^gpu_ms=[0-9]+(\.[0-9]+)?$/) gpu_ms = substr($i, 8)
      }
      if (fps == "" || frame_ms == "" || gpu_ms == "") next
      n++; f[n] = fps + 0; fm[n] = frame_ms + 0; g[n] = gpu_ms + 0; sum += fps
    }
    END {
      if (!n) { print name ": no data"; exit 1 }
      for (i = 1; i <= n; i++) s[i] = f[i]
      for (i = 2; i <= n; i++) { v = s[i]; j = i - 1; while (j > 0 && s[j] > v) { s[j + 1] = s[j]; j-- } s[j + 1] = v }
      for (i = 1; i <= n; i++) { if (f[i] >= 20) a++; if (f[i] >= 25) b++; if (f[i] >= 30) c++ }
      med = (n % 2) ? s[(n + 1) / 2] : (s[n / 2] + s[n / 2 + 1]) / 2
      printf "%s: n=%d min=%.1f p5=%.1f p10=%.1f med=%.1f mean=%.1f >=20:%.0f%% >=25:%.0f%% >=30:%.0f%%\n", name, n, s[1], s[int(n * .05) + 1], s[int(n * .1) + 1], med, sum / n, 100 * a / n, 100 * b / n, 100 * c / n
      if (detail) for (i = 1; i <= n; i++) printf "%d s  %.2f fps  frame %.1f ms  gpu %.1f ms\n", i * 5, f[i], fm[i], g[i]
    }' < "$log"; then
    :
  else
    code=$?
    printf 'score-bench: failed to score %s (exit %s)\n' "$log" "$code" >&2
    [ "$status" -ne 0 ] || status=$code
  fi
done
exit "$status"
