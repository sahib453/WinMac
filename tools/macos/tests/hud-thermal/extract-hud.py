import sys

src = open(sys.argv[1], "r", encoding="utf-8").read()

def extract(start_marker, end_marker, include_end=True):
    i = src.index(start_marker)
    j = src.index(end_marker, i)
    return src[i:j + (len(end_marker) if include_end else 0)]

present_src = extract("static NSString *const PRESENT_SOURCE =", '    "}\\n";')
char_code = extract("static uint8_t hud_char_code(char ch)", "\n}\n")
thermal_helpers = extract("static const char *hud_thermal_name(int level)", "\n// The counter of a real frame.", include_end=False)

with open(sys.argv[2], "w", encoding="utf-8") as out:
    out.write("#import <Foundation/Foundation.h>\n")
    out.write("#import <Metal/Metal.h>\n")
    out.write("#include <notify.h>\n")
    out.write("#include <stdio.h>\n")
    out.write("#include <string.h>\n\n")
    out.write(present_src + "\n\n")
    out.write(char_code + "\n\n")
    out.write(thermal_helpers + "\n")
