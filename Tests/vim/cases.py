"""Differential Vim test cases: (\"group/name\", buffer, line, col, keys[, {opts}]).

line/col are 1-based (col counts characters).  Keys use Vim notation: <Esc> <CR> <BS> <Tab>
<C-r> <C-a> <Left> <Right> <Up> <Down> <lt>.  opts: {"noreg": True} skips the register check.

Avoid keys after a command that fails in Vim: Vim flushes typeahead on an error, the
editor does not, so the remaining keys would run in one and not the other.
"""

# Ground-truth Vim options, matched to Pebble Code's conventions: two-space indent,
# spaces not tabs (tabs drawn 2 wide), auto/smart indent copying the existing indent, modern backspace, no double space after '.' on J.
VIM_OPTIONS = "nocompatible ts=2 sw=2 sts=2 et ai ci si nojs bs=indent,eol,start nrformats=bin,hex"

C = """#include <pebble.h>

static Window *s_window;
static TextLayer *s_time_layer;

static void update_time(struct tm *s_time) {
  static char s_buffer[8];
  strftime(s_buffer, sizeof(s_buffer), "%H:%M", s_time);
  if (s_time->tm_hour > 12) { foo(a[1], (b + c)); }
  text_layer_set_text(s_time_layer, s_buffer);
}

int main(void) {
  init();
  app_event_loop();
}"""

W = "foo bar baz\n  indented(text) here, ok;\n\nx\nlast-word end."
NL = "one two\nthree four\nfive\n"            # trailing newline -> empty last line
SHORT = "a long line here\nab\n\nanother long line\nz"
TO = 'call(foo, "bar baz", \'q\') [x, y] {a; b} <t> end'
ML = "int f() {\n  if (x) {\n    y();\n  }\n  return 0;\n}"
PUN = "s_time->tm_hour = a.b(c) + d[e]; // x-y z"
NUM = "val = 41; x-1 7 0x0f end"
PARA = "first para\nline two\n\nsecond para\nmore\n\n\nthird"

CASES = []


def add(name, text, line, col, keys, **opts):
    CASES.append((name, text, line, col, keys, opts) if opts else (name, text, line, col, keys))


# ---------------------------------------------------------------------------------------
# Motions: every motion, plain and under d / y / c, from several starting points, with
# and without a count.

MOTIONS = ["h", "l", "j", "k", "w", "W", "b", "B", "e", "E", "ge", "gE", "0", "^", "$", "_",
           "gg", "G", "{", "}", "%", "<CR>", "+", "-", "<Left>", "<Right>", "<Up>", "<Down>",
           " ", "<BS>", "<C-n>", "<C-p>"]
COUNTLESS = {"0", "%"}
STARTS = [("C", C, 1, 1), ("C", C, 6, 14), ("C", C, 8, 5), ("C", C, 9, 20), ("C", C, 9, 49),
          ("C", C, 16, 1), ("W", W, 2, 3), ("W", W, 3, 1), ("W", W, 5, 9), ("NL", NL, 3, 3),
          ("PUN", PUN, 1, 7)]

for bname, buf, l, c in STARTS:
    for m in MOTIONS:
        for count in ("", "2", "3"):
            if count and m in COUNTLESS:
                continue
            if count == "3" and m not in ("w", "b", "e", "j", "k", "}", "{", "G", "$", "W", "ge"):
                continue
            tag = f"{bname}{l}_{c}_{count}{m}"
            add(f"motion/{tag}", buf, l, c, count + m)
            add(f"op_d/{tag}", buf, l, c, "d" + count + m)
            add(f"op_y/{tag}", buf, l, c, "y" + count + m)
            if count != "3":
                add(f"op_c/{tag}", buf, l, c, "c" + count + m + "X<Esc>")

# Counts on both sides of the operator.
add("counts/2d3w", C, 6, 1, "2d3w")
add("counts/3dw", C, 8, 3, "3dw")
add("counts/d2w_eol", W, 1, 5, "d2w")
add("counts/2dd", W, 1, 1, "2dd")
add("counts/3dd_past_end", W, 4, 1, "3dd")
add("counts/5j_past_end", W, 2, 3, "5j")
add("counts/5k_past_start", W, 3, 1, "5k")
add("counts/20l", W, 1, 1, "20l")
add("counts/3G", C, 1, 1, "3G")
add("counts/99G", C, 3, 1, "99G")
add("counts/2gg", C, 9, 5, "2gg")
add("counts/d3G", C, 6, 5, "d3G")
add("counts/2_", W, 1, 5, "2_")
add("counts/d2_", W, 1, 5, "d2_")
add("counts/2dollar", W, 1, 5, "2$")
add("counts/d2dollar", W, 1, 5, "d2$")
add("counts/10dollar_past_end", W, 4, 1, "10$")

# Sticky column, $ stickiness, clamping.
add("column/sticky_j", SHORT, 1, 10, "j")
add("column/sticky_jj", SHORT, 1, 10, "jj")
add("column/sticky_jjj", SHORT, 1, 10, "jjj")
add("column/sticky_jjjk", SHORT, 1, 10, "jjjk")
add("column/sticky_3j", SHORT, 1, 10, "3j")
add("column/dollar_j", SHORT, 1, 3, "$j")
add("column/dollar_jj", SHORT, 1, 3, "$jj")
add("column/dollar_jjj", SHORT, 1, 3, "$jjj")
add("column/dollar_jjjk", SHORT, 4, 3, "$kkk")
add("column/l_at_eol", SHORT, 2, 2, "l")
add("column/5l_clamps", SHORT, 2, 1, "5l")
add("column/x_at_eol", SHORT, 1, 16, "x")
add("column/x_then_j", SHORT, 1, 16, "xj")
add("column/h_resets_sticky", SHORT, 1, 10, "jhj")
add("column/A_esc", SHORT, 1, 3, "A<Esc>")
add("column/a_esc_eol", SHORT, 2, 2, "a<Esc>")
add("column/i_esc_col1", SHORT, 1, 1, "i<Esc>")
add("column/i_esc_mid", SHORT, 1, 5, "i<Esc>")
add("column/o_esc", SHORT, 1, 5, "o<Esc>")
add("column/dd_then_column", C, 7, 9, "dd")
add("column/j_onto_empty_then_l", SHORT, 2, 2, "jl")
add("column/G_keeps_firstnonblank", C, 1, 5, "G")
add("column/gg_from_end", C, 15, 5, "gg")
add("column/w_onto_empty_line", W, 2, 26, "w")
add("column/e_skips_empty", W, 2, 26, "e")
add("column/b_onto_empty_line", W, 4, 1, "b")
add("column/w_at_end_of_file", W, 5, 11, "w")
add("column/e_at_end_of_file", W, 5, 13, "e")
add("column/b_at_start", W, 1, 1, "b")
add("column/ge_at_start", W, 1, 2, "ge")
add("column/w_trailing_newline", NL, 3, 1, "w")
add("column/j_to_trailing_empty", NL, 3, 3, "j")
add("column/G_trailing_newline", NL, 1, 3, "G")

# f F t T ; ,
FT = "a,b,c,d; (e, f) g,h"
for keys in ["f,", "2f,", "F,", "t,", "2t,", "T,", "f,;", "f,;;", "f,;,", "t,;", "t,;;", "T,;", "F,;",
             "f,2;", "fz", "f(", "t(", "dt,", "df,", "d2f,", "dT,", "dF,", "ct;X<Esc>", "cf;X<Esc>", "yt;",
             "f,d;", "t,d;", "f,y,", "3f,", "4f,"]:
    for col in (1, 5, 11):
        add(f"find/{col}_{keys}", FT, 1, col, keys)
add("find/t_adjacent", "ab,c,d", 1, 2, "t,")
add("find/t_adjacent_repeat", "ab,c,d", 1, 2, "t,;")
add("find/T_adjacent_repeat", "a,b,cd", 1, 4, "T,;")
add("find/f_other_line_fails", "abc\nx,y", 1, 1, "f,")

# % matching
PCT = "if (a[1] && (b)) { c; }"
for col in (1, 4, 5, 7, 12, 15, 16, 18, 23, 20):
    for keys in ("%", "d%", "y%", "c%X<Esc>"):
        add(f"percent/{col}_{keys}", PCT, 1, col, keys)
add("percent/multiline_open", ML, 1, 9, "%")
add("percent/multiline_close", ML, 6, 1, "%")
add("percent/multiline_d", ML, 2, 3, "d%")
add("percent/none", "abc def", 1, 2, "%")

# { } paragraphs
for l in (1, 2, 3, 4, 6, 7, 8):
    for keys in ("}", "{", "2}", "2{", "d}", "d{", "y}", "c}X<Esc>", "d2}"):
        add(f"para/{l}_{keys}", PARA, l, 2 if l in (1, 2, 4, 5, 8) else 1, keys)

# Search
SR = "foo bar\nbaz foo\nfoobar foo.\nqux bar"
for (l, c) in ((1, 1), (2, 5), (4, 1), (3, 1)):
    for keys in ("/foo<CR>", "/foo<CR>n", "/foo<CR>nn", "/foo<CR>nnn", "/foo<CR>N", "?foo<CR>", "?foo<CR>n",
                 "?foo<CR>N", "*", "*n", "#", "#n", "*N", "/bar<CR>", "/ba.<CR>n", "d/bar<CR>", "y/bar<CR>",
                 "c/bar<CR>X<Esc>", "/foo<CR>dn", "/foo<CR>dN", "/foo<Esc>", "/<BS>", "/foo<CR>/<CR>",
                 "/\\<foo\\><CR>n", "/foo\\|qux<CR>n", "/o\\+<CR>n", "/foo.<CR>"):
        add(f"search/{l}_{c}_{keys}", SR, l, c, keys)
add("search/paren_literal", "f(x) g(y)", 1, 1, "/g(<CR>")
add("search/regex_group", "aXa bYb cZc", 1, 1, "/\\(b\\)Y\\1<CR>")
add("search/star_word_boundary", "foo foobar foo", 1, 1, "*")
add("search/star_on_punct_moves_to_word", "  (foo) foo", 1, 1, "*")
add("search/star_underscore", "s_time x s_time_layer s_time", 1, 3, "*")

# Text objects
TO_POS = [3, 6, 8, 11, 12, 13, 16, 20, 21, 24, 25, 27, 28, 30, 31, 33, 34, 37, 38, 41, 43, 44]
for obj in ["iw", "aw", "iW", "aW", 'i"', 'a"', "i'", "a'", "i(", "a(", "ib", "ab", "i)", "a)",
            "i[", "a[", "i]", "i{", "a{", "iB", "aB", "i}", "i<", "a<", "i>"]:
    for col in TO_POS:
        add(f"textobj/{col}_d{obj}", TO, 1, col, "d" + obj)
    for col in (6, 13, 28):
        add(f"textobj/{col}_y{obj}", TO, 1, col, "y" + obj)
        add(f"textobj/{col}_c{obj}", TO, 1, col, "c" + obj + "X<Esc>")
NEST = "f(a, g(b, c), d)"
for col in (1, 2, 3, 6, 7, 8, 12, 13, 16):
    for keys in ("di(", "da(", "ci(X<Esc>", "2di(", "dib"):
        add(f"nested/{col}_{keys}", NEST, 1, col, keys)
for (l, c) in ((1, 1), (1, 9), (2, 3), (2, 9), (3, 5), (4, 3), (5, 3), (6, 1)):
    for keys in ("diB", "daB", "di{", "ci{X<Esc>", "yi{", "di(", "da(", "2diB"):
        add(f"block/{l}_{c}_{keys}", ML, l, c, keys)
WS = "foo   bar baz\n  qux  "
for c in (1, 3, 4, 5, 7, 11, 13):
    for keys in ("diw", "daw", "ciwX<Esc>", "yiw", "diW", "daW", "2diw", "2daw", "d3iw"):
        add(f"wordobj/{c}_{keys}", WS, 1, c, keys)
for c in (1, 2, 3, 6, 7):
    for keys in ("diw", "daw", "daW"):
        add(f"wordobj/l2_{c}_{keys}", WS, 2, c, keys)
for c in (1, 3, 7, 8, 10, 15, 17, 20, 29, 34):
    for keys in ("diw", "daw", "diW", "ciwX<Esc>"):
        add(f"punctobj/{c}_{keys}", PUN, 1, c, keys)
QQ = 'x = "a\\"b" + "c" + \'d\''
for c in (1, 5, 6, 7, 9, 10, 12, 15, 17, 21):
    for keys in ('di"', 'da"', 'ci"X<Esc>', "di'", "da'"):
        add(f"quoteobj/{c}_{keys}", QQ, 1, c, keys)
for (l, c) in ((1, 3), (2, 1), (3, 1), (4, 2), (7, 1), (8, 2)):
    for keys in ("dip", "dap", "yip", "cipX<Esc>", "2dap"):
        add(f"paraobj/{l}_{keys}", PARA, l, c, keys)

# Simple commands
for (l, c) in ((1, 1), (1, 5), (1, 11), (2, 1), (2, 3), (3, 1), (5, 14), (5, 1)):
    for keys in ("x", "3x", "20x", "X", "3X", "D", "2D", "CX<Esc>", "2CX<Esc>", "sZ<Esc>", "3sZ<Esc>",
                 "SZ<Esc>", "2SZ<Esc>", "ccZ<Esc>", "3ccZ<Esc>", "Y", "2Y", "yyp", "yyP", "yy3p", "Yp", "ddp", "ddP",
                 "dd", "3dd", "yy", "ra", "3ra", "20ra", "r<CR>", "J", "3J", "gJ", "3gJ", "~", "5~", "20~", "xp",
                 "yiwP", "yiwp", "yw$p", "ywP", "yw3p", "dwP", ">>", "3>>", "<<", ">j", "<k", ">G", "<lt>lt>",
                 ">>>>", ">>.", "<C-a>", "<C-x>", "5<C-a>", "i<CR><Esc>"):
        add(f"cmd/{l}_{c}_{keys}", W, l, c, keys)
for (l, c) in ((1, 1), (2, 3), (3, 1)):
    for keys in ("x", "dd", "J", "p", "P", "yyp", "Yp", "ddp", "ddP", "D", "~", "r!", ">>", "<<", "o<Esc>", "O<Esc>"):
        add(f"cmd_nl/{l}_{c}_{keys}", NL, l, c, keys)
for (l, c) in ((1, 1), (2, 1), (5, 1)):
    for keys in ("yyjp", "yyjP", "yyGp", "yyGP", "ddGp", "Gddggp", "dGp", "yGGp"):
        add(f"cmd_lines/{l}_{c}_{keys}", W, l, c, keys)
add("cmd/dd_only_line", "solo", 1, 2, "dd")
add("cmd/dd_last_line", "a\n  b\nc", 3, 1, "dd")
add("cmd/dd_last_line_p", "a\n  b\nc", 3, 1, "ddp")
add("cmd/J_close_paren", "foo(\n  )", 1, 2, "J")
add("cmd/J_trailing_space", "foo  \n  bar", 1, 1, "J")
add("cmd/J_empty_next", "foo\n\nbar", 1, 1, "J")
add("cmd/J_from_empty", "\nbar", 1, 1, "J")
add("cmd/J_last_line", "foo\nbar", 2, 1, "J")
add("cmd/gJ_keeps_space", "foo\n  bar", 1, 1, "gJ")
add("cmd/J_count_past_end", "a\nb\nc", 2, 1, "5J")
add("cmd/tilde_punct", "a-B_c", 1, 1, "5~")
add("cmd/tilde_end", "abC", 1, 3, "~")
add("cmd/r_empty_line", "\nx", 1, 1, "ra")
add("cmd/x_empty_line", "\nx", 1, 1, "x")
add("cmd/D_empty_line", "\nx", 1, 1, "D")
add("cmd/p_empty_line", "ab\n\nx", 1, 1, "yl jp")
add("cmd/p_empty_buffer_line", "ab\n\nx", 1, 1, "yljp")
add("cmd/P_charwise_count", "ab", 1, 2, "yl3P")
add("cmd/p_multiline_charwise", "abc\ndef\nghi", 1, 2, "vjy$p")
add("cmd/P_multiline_charwise", "abc\ndef\nghi", 1, 2, "vjyGP")
for num_col in (1, 7, 8, 9, 12, 13, 14, 15, 17, 18, 19, 21, 23):
    for keys in ("<C-a>", "<C-x>", "5<C-a>", "50<C-x>"):
        add(f"incr/{num_col}_{keys}", NUM, 1, num_col, keys)
add("incr/no_number", "abc def", 1, 1, "<C-a>")
add("incr/word_dash", "foo-3", 1, 1, "<C-a>")
add("incr/negative", "x -5 y", 1, 1, "<C-a>")
add("incr/to_negative", "x 1 y", 1, 1, "3<C-x>")
add("incr/dot", "a 5 b 5", 1, 1, "<C-a>w.")

# Undo / redo: one step per command, insert sessions are one step.
UNDO = ["xxu", "xxuu", "3xu", "ddu", "dduu", "ddjddu", "ciwfoo<Esc>u", "ciwfoo<Esc>uu<C-r>", "ifoo<Esc>u",
        "ifoo<Esc>abar<Esc>u", "ifoo<CR>bar<Esc>u", "ofoo<Esc>u", "Ofoo<Esc>u", "Abar<Esc>u", "Jxu", "Jxuu",
        ">>u", "yyPu", "pu", "xu<C-r>", "xxuu<C-r>", "xxuu<C-r><C-r>", "dwu", "Dux", "~u", "3~u", "rxu",
        "<C-a>u", "xx2u", "xxx2u<C-r>", "ccfoo<Esc>u", "Sfoo<Esc>u", "sfoo<Esc>u", "Cfoo<Esc>u",
        "x.u", "x.uu", "dw.u", "ciwfoo<Esc>w.u", "Vjdu", "vjdu", "Vj>u", "vU" + "u", "viwyviwpu",
        ":s/o/0/g<CR>u", "ifoo<BS><BS>x<Esc>u", "ifoo<Esc>u<C-r>", "uuu", "<C-r>", "x<C-r>",
        "ifoo<Esc>0x2u", "afoo<Esc>u", "ofoo<CR>bar<Esc>u", "ixx<Esc>xu", "ddpu", "yyp2u"]
for keys in UNDO:
    add(f"undo/{keys}", W, 1, 5, keys)
    add(f"undo2/{keys}", C, 9, 7, keys)

# Dot repeat
DOT = ["x.", "x..", "3x.", "dw.", "dw..", "de.", "d2w.", "ciwfoo<Esc>w.", "ciwfoo<Esc>w.w.", "cwX<Esc>w.",
       "dd.", "2dd.", ">>.", "<<.", ">>j.", "ifoo<Esc>j.", "afoo<Esc>j.", "Abar<Esc>j.", "Ibar<Esc>j.",
       "ofoo<Esc>.", "Ofoo<Esc>.", "~.", "~..", "3~.", "ral.", "3ral.", "J.", "p.", "yyp.", "D.", "Dj.",
       "CX<Esc>j.", "sX<Esc>l.", "SX<Esc>j.", "ccX<Esc>j.", "dt).", "df(.", "ct(X<Esc>j.", "<C-a>.", "5<C-a>.",
       "xp.", "ddp.", "2.", "x3.", "dw2.", "3ifoo<Esc>", "3ifoo<Esc>.", "3afoo<Esc>j.", "3ofoo<Esc>",
       "3Ofoo<Esc>", "3Abar<Esc>", "3Ibar<Esc>", "ifoo<BS>x<Esc>j.", "ifoo<CR>bar<Esc>j.", "Vjd.", "Vd.",
       "vlld.", "vllc+<Esc>w.", "Vj>.", "v~w.", "vUw.", "viwd.", "diw.", "daw.", "di(.", "ci(X<Esc>.",
       "x:3<CR>.", "/foo<CR>x.", "x/a<CR>."]
for keys in DOT:
    add(f"dot/{keys}", C, 9, 3, keys)
    add(f"dot2/{keys}", W, 1, 5, keys)

# Insert mode
for (l, c) in ((1, 1), (1, 5), (1, 11), (2, 1), (2, 5), (3, 1), (5, 14)):
    for keys in ("ifoo<Esc>", "afoo<Esc>", "Ifoo<Esc>", "Afoo<Esc>", "ofoo<Esc>", "Ofoo<Esc>", "ifoo<BS><Esc>",
                 "i<BS><Esc>", "a<BS><BS><Esc>", "ifoo<CR>bar<Esc>", "a<CR><Esc>", "o<CR>x<Esc>", "A<CR>x<Esc>",
                 "2ofoo<Esc>", "3ix<Esc>", "gIx<Esc>", "ix<Esc>gi y<Esc>"):
        add(f"insert/{l}_{c}_{keys}", W, l, c, keys)
for (l, c) in ((5, 3), (6, 3), (9, 30), (13, 1), (16, 1)):
    for keys in ("ofoo<Esc>", "Ofoo<Esc>", "A<CR>x<Esc>", "ccx<Esc>", "Sx<Esc>"):
        add(f"indent/{l}_{c}_{keys}", C, l, c, keys)

# Visual
VIS = ["vd", "vld", "vjd", "vkd", "v$d", "v$y", "vey", "v3ld", "vjy", "vjoy", "vllohd", "vjjoky", "vwy", "vbd",
       "v2wd", "vGd", "vggd", "vjc+<Esc>", "vecX<Esc>", "vlsZ<Esc>", "vx", "vX", "vD", "vY", "vCX<Esc>", "vSX<Esc>",
       "vjx", "vjX", "v>", "vj>", "v<", "vj<", "v3>", "v~", "vjU", "vju", "vlllU", "vJ", "vjJ", "vjjJ", "vjgJ",
       "v<Esc>", "vjj<Esc>", "vjo<Esc>", "vl<Esc>", "vjVd", "vjVy", "Vjvd", "Vjvy", "vV<Esc>", "vv",
       "viwd", "viwy", "vawd", "vi(d", "va(d", "vi{d", "viwiwd", "vjiwd", "v/foo<CR>d", "v%d", "vf,d", "vt,y",
       "vra", "vjra", "yiwwviwp", "yiwwviwP", "yyjviwp", "yiwjVp", "yyjVp", "vjyGvp",
       "Vd", "Vy", "Vjd", "Vjy", "Vkd", "Vjjd", "VGd", "Vggd", "Vjc+<Esc>", "VcX<Esc>", "VsX<Esc>", "Vx", "VD",
       "VY", "VC+<Esc>", "V>", "Vj>", "V<", "Vj<", "V3>", "V~", "VU", "Vu", "VJ", "VjJ", "VjjJ", "V<Esc>",
       "Vjj<Esc>", "Vjo<Esc>", "Vjokd", "Vjokky", "Vj$d", "V%d", "Vip" + "d", "Vjra", "V:s/o/0/g<CR>",
       "Vj:s/o/0/g<CR>", "vj:s/o/0/<CR>", "v:<Esc>", "Vj:<Esc>", "vjyP", "Vjyp", "VjyP", "v3jd", "V2jd",
       "2Vd", "vjd.", "Vjd.", "vl~.", "Vj>."]
for (bname, buf, l, c) in (("C", C, 8, 5), ("C", C, 9, 9), ("W", W, 1, 5), ("W", W, 4, 1), ("NL", NL, 3, 2),
                           ("ML", ML, 2, 7)):
    for keys in VIS:
        add(f"visual_{bname}/{l}_{c}_{keys}", buf, l, c, keys)

# Command line
CL = "alpha beta\n  gamma alpha\n\ndelta alpha alpha\nend"
for (l, c) in ((1, 1), (2, 5), (4, 3), (5, 2)):
    for keys in (":3<CR>", ":1<CR>", ":0<CR>", ":$<CR>", ":5<CR>", ":s/a/A/<CR>", ":s/a/A/g<CR>",
                 ":%s/a/A/g<CR>", ":%s/a/A/<CR>", ":%s/alpha/X/g<CR>", ":s/zzz/y/<CR>", ":%s/\\(al\\)pha/<\\1>/g<CR>",
                 ":%s/a\\+/-/g<CR>", ":%s/alpha\\|beta/w/g<CR>", ":%s/\\<alpha\\>/&&/g<CR>", ":s/a/(&)/g<CR>",
                 ":%s/ /_/g<CR>", ":%s/a.p/X/g<CR>", ":s#a#/#g<CR>", ":s/a//g<CR>", ":%s/^/> /<CR>",
                 ":%s/$/;/<CR>", ":%s/a$/Z/<CR>", ":2,4s/a/A/g<CR>", ":.s/a/A/<CR>", ":.,$s/a/A/<CR>",
                 ":noh<CR>x", ":3<Esc>", ":<BS>", ":3<BS><BS>", ":nohlsearch<CR>",
                 ":%s/A/Z/gi<CR>", ":s/x\\(y/z/<CR>", ":2<CR>x", ":4<CR>dd", ":s/A/Q/i<CR>"):
        add(f"cmdline/{l}_{c}_{keys}", CL, l, c, keys)

# gu / gU / g~ / g? operators and their doubled forms.
for (l, c) in ((1, 1), (1, 5), (2, 5), (5, 3)):
    for keys in ("gUiw", "guiw", "g~iw", "gUw", "gU$", "g~~", "g~g~", "gUU", "gUgU", "guu", "gUj", "3g~~", "g??",
                 "gUiw.", "gUiwj.", "g~e"):
        add(f"caseop/{l}_{c}_{keys}", W.upper() if keys.startswith("gu") else W, l, c, keys)

# Edge cases: tiny buffers, registers, less common commands.
EDGE_BUFS = {"empty": "", "char": "x", "nl": "\n", "two_empty": "\n\n", "spaces": "   ", "tabs": "\tfoo\tbar\n\t\tbaz"}
EDGE_KEYS = ["x", "X", "dd", "D", "J", "p", "P", "yyp", "u", "<C-r>", "w", "b", "e", "ge", "$", "0", "^", "G", "gg",
             "}", "{", "%", "v<Esc>", "vd", "Vd", "Vy", "o<Esc>", "Ox<Esc>", "ix<Esc>", "ax<Esc>", "A<Esc>", "cc<Esc>",
             "S<Esc>", "s<Esc>", "C<Esc>", "~", "rq", "diw", "daw", "di(", "<C-a>", "yiwP", "dw", "cwX<Esc>", "x.", "dd.",
             "j", "k", "l", "h", "<BS>", " ", "W", "B", "E", "*", "#", "n"]
for bname, buf in EDGE_BUFS.items():
    for keys in EDGE_KEYS:
        add(f"edge_{bname}/{keys}", buf, 1, 1, keys)
X = "  call(foo, bar)  \n  /* note */ x = s_time->tm_hour;\n\tif (a) { b; }\nend"
for (l, c) in ((1, 1), (1, 6), (2, 4), (2, 12), (3, 2), (3, 11), (4, 2)):
    for keys in ['"_dd', '"_dwP', '"_x', '"add"ap', "yiwgp", "yiwgP", "yygp", "yygP", "ix<Esc>jgiy<Esc>", "gIz<Esc>",
                 "g_", "dg_", "[(", "d[(", "[{", "])", "]}", "d])", "%", "d%", "g*", "g#", "g*n", ":s/a/A/<CR>j&",
                 ":s/a/A/g<CR>j:&&<CR>", "d/x<CR>", "d/x<CR>.", "c/x<CR>Z<Esc>", "c/x<CR>Z<Esc>j0.", "y?c<CR>",
                 "3/a<CR>", "2n", ":2,3d<CR>", ":%y<CR>P", ":.,+1j<CR>", ":2,3><CR>", ":%<lt><CR>", ":2<CR>x",
                 "ct;Z<Esc>", "cfaZ<Esc>.", "f(ci(Q<Esc>", "di(", "ci)Q<Esc>", "yi(P", "vi(y", "va(d", "vi(i(d",
                 "dib", "2cwZ<Esc>", "ce<Esc>", "cE<Esc>", "cW<Esc>", "dE", "dW", "yE", "3e", "3ge", "d3ge",
                 "fe;;", "Fa,", "tm;", "2fa", "d2t;", "J", "gJ", "3J", "rx", "4rx", "~~~", "g~iw", "gUU", "guiW",
                 "<C-a><C-a>", "10<C-x>", ">>", "<<", "3>>", ">ip", "<ip", "dap", "yapP", "vipd", "vapy",
                 "vjJ", "Vjr-", "vee~", "ve<lt>", "vj>", "V>.", "viw<C-c>", "v<C-[>"]:
        add(f"extra/{l}_{c}_{keys}", X, l, c, keys)
